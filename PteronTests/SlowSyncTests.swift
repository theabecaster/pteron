import GlanceModel
import RexKit
import SwiftUI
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
                await reached()
                taken += 1
                end()
            }
        }

        /// The sync waits in its next step: what changes now is seen after that one.
        func reached() async {
            let waiting = await eventually { self.waits }
            XCTAssertTrue(waiting, "after \(taken) steps")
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

        init(tunnels: Bool = true) async throws {
            // With tunnels, so that the ports are read.
            var creators = ServerEventsTests.creators()
            creators["creators"] = creators.arr("creators") + [["name": "com.superlogical.tunnel", "host_id": "host-a",
                                                                "flavors": [["flavor": PortForward.flavor]]] as JSONObject]
            rig = try await Rig(revision: 18, creators: tunnels ? .result(creators) : nil)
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
        await l.steps.reached()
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
        l.rig.server.readNow()
        await l.steps.pass()
        await assertWhole(l.rig, "the second alone")
        XCTAssertEqual(l.rig.fake.count("session.bootstrap"), 2)
        XCTAssertEqual(l.rig.fake.count("session.attach"), 4)
    }

    /// In front again after Require Face ID or Control Center: the sync under way answers it.
    func testComingToTheFrontDuringASyncStartsNoOther() async throws {
        let l = try await Launch()
        defer { l.stop() }
        await l.held()
        l.rig.server.resume()
        await l.steps.pass(2)
        await l.steps.reached()
        l.rig.server.readNow()
        await l.steps.pass()
        await assertWhole(l.rig, "the first alone")
        XCTAssertEqual(l.rig.fake.count("session.bootstrap"), 1)
    }

    /// The background came while the sessions were attached, and nothing is waited for: the reads stay out all the same.
    func testNothingIsReadInTheBackgroundAlsoWithNothingToWaitFor() async throws {
        let l = try await Launch()
        defer { l.stop() }
        l.rig.fake.delay("session.attach", seconds: 0.5)
        l.rig.server.readNow()
        l.connectOnCellular()
        let out = await eventually { l.rig.fake.count("session.attach") == 2 }
        XCTAssertTrue(out)
        l.rig.server.enteredBackground()
        l.rig.server.scheduleResync(after: 0)
        let ended = await eventually { !l.rig.server.syncing }
        XCTAssertTrue(ended)
        XCTAssertEqual(others(l.rig), [])
        XCTAssertEqual(l.rig.fake.count("session.bootstrap"), 1, "the return reads")
        l.rig.server.resume(fromBackground: true)
        await assertWhole(l.rig, "the return")
        XCTAssertEqual(l.rig.fake.count("session.bootstrap"), 2)
    }

    /// What is left of the wait goes over to the next connection until one has brought the tabs.
    func testADropBeforeTheTabsLeavesTheWaitAsItWas() async throws {
        let l = try await Launch()
        defer { l.stop() }
        l.showPane()
        l.rig.setAttach("session:2", FakeRexServer.Reply.none)
        l.connectOnCellular()
        let out = await eventually { l.rig.fake.count("session.attach") == 2 }
        XCTAssertTrue(out)
        l.rig.server.readNow()
        l.rig.setAttach("session:2", nil)
        l.rig.fake.forget()
        l.rig.fake.dropAll()
        await assertWhole(l.rig, "the next connection")
        XCTAssertEqual(l.steps.taken, 0)
        l.rig.fake.dropAll()
        let again = await eventually { l.rig.server.connectionSerial == 3 && l.steps.waits }
        XCTAssertTrue(again, "one that had the tabs starts over")
    }

    /// The person answers an agent from the watch or a notification: that waits for no part of a sync.
    func testAnEnterGoesAtEveryMomentOfASync() async throws {
        let l = try await Launch(), rig = l.rig
        defer { l.stop() }
        func enter(_ when: String) async {
            let channel = LiveActionChannel(rig.server), before = rig.fake.count("\(Self.terminal).write")
            let statuses = await channel.statuses(session: "session:2", block: "block:2a")
            XCTAssertEqual(statuses?["claude"]?.state, "working", when)
            let delivery = await channel.write("\r", session: "session:2", block: "block:2a", within: 60) { true }
            XCTAssertEqual(delivery, .delivered, when)
            XCTAssertEqual(rig.fake.count("\(Self.terminal).write"), before + 1, when)
            XCTAssertTrue(rig.server.syncing, when)
        }
        rig.fake.reply("\(Self.terminal).write", [:])
        rig.fake.delay("session.bootstrap", seconds: 1)
        l.showPane()
        l.connectOnCellular()
        let asked = await eventually { rig.fake.count("session.bootstrap") == 1 }
        XCTAssertTrue(asked)
        await enter("with the first call out")
        let waits = await eventually { l.steps.waits }
        XCTAssertTrue(waits)
        await enter("while the sync waits for the panes")
        rig.fake.reply("server.whoami", .none)
        rig.server.readNow()
        await l.steps.pass()
        let rest = await eventually { rig.fake.count("server.whoami") == 1 }
        XCTAssertTrue(rest)
        await enter("while it reads the rest")
    }

    /// A session that comes during the wait shows, and its panes are asked about with the others, once.
    func testAPaneThatComesDuringTheWaitIsReadWithTheOthers() async throws {
        let l = try await Launch(), rig = l.rig
        defer { l.stop() }
        await l.held()
        rig.fake.send(event: "session_created", ["session": ["session_id": "session:3", "label": "new"] as JSONObject])
        let shows = await eventually { rig.server.views["session:3"] != nil }
        XCTAssertTrue(shows)
        await l.steps.pass(2)
        await l.steps.reached()
        XCTAssertEqual(others(rig), [])
        rig.server.readNow()
        await l.steps.pass()
        await rig.settle()
        for method in ["program_status", "title", "process"] {
            let panes = rig.fake.calls("\(Self.terminal).\(method)").compactMap { $0.str("block_id") }
            XCTAssertEqual(panes.sorted(), ["block:1a", "block:1b", "block:2a", "block:2b", "block:3a", "block:3b"], method)
        }
    }

    // MARK: Ports

    /// A page of the computer is open while the creators' list, which says whether it can go on, is still on its way.
    func testAnOpenPageEndsOnlyOnceTheServerIsKnownToHaveNoTunnels() async throws {
        for tunnels in [true, false] {
            let l = try await Launch(tunnels: tunnels), rig = l.rig
            defer { l.stop() }
            rig.fake.delay("block_creator.list", seconds: 1)
            var notices: [String] = []
            let listener = StubListener()
            let name = "SlowSyncTests-\(UUID().uuidString)"
            let d = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { d.removePersistentDomain(forName: name) }
            let page = PortForward(tag: { "a1b2c3d4" }, ledger: TunnelLedger(defaults: d), makeListener: { listener })
            page.beginBackground = { _ in {} }
            page.notify = { notices.append($0) }
            _ = try await page.open(.init(sessionID: "session:1", port: 5173, dialHost: "127.0.0.1"), on: rig.server)
            rig.server.forward = page
            rig.server.readNow()
            l.connectOnCellular()
            let whole = await eventually { rig.fake.count("client.keymap") == 1 && !rig.server.syncing }
            XCTAssertTrue(whole)
            if rig.server.creatorsTask != nil { XCTAssertEqual(notices, [], "not known yet") }
            let known = await eventually { rig.server.creatorsTask == nil }
            XCTAssertTrue(known)
            let ended = tunnels ? await within(0.3) { !notices.isEmpty } : await eventually { !notices.isEmpty }
            XCTAssertEqual(ended, !tunnels)
            page.close()
        }
    }

    func testAServerWithoutTunnelsIsAskedForNoPorts() async throws {
        let l = try await Launch(tunnels: false)
        defer { l.stop() }
        await l.held()
        l.rig.server.readNow()
        await l.steps.pass()
        await l.rig.settle()
        XCTAssertEqual(l.rig.fake.count("\(Self.terminal).ports"), 0)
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

    /// The views themselves: what lists every computer's agents or a computer's ports ends the wait as it comes up, and
    /// the sidebar a launch comes up with, in the mode it had, doesn't.
    func testTheListsEndTheWaitAsTheyComeUp() async throws {
        let views: [(why: String, ends: Bool, view: @MainActor (AppModel, ServerConnection) -> AnyView)] = [
            ("the ports", true, { m, s in AnyView(PortsList(server: s, title: "Ports", theme: m.prefs.theme) { _ in }) }),
            ("the board", true, { m, _ in AnyView(LiveBoard(theme: m.prefs.theme, onOpen: { _ in }, onMore: {})) }),
            ("the Agents sheet", true, { _, _ in AnyView(AgentsSheet()) }),
            ("a launch in Sessions", false, { _, _ in AnyView(RootView()) }),
            ("a launch in Agents", false, { _, _ in AnyView(RootView(mode: .agents)) }),
        ]
        for v in views {
            let name = "SlowSyncTests-\(UUID().uuidString)"
            let d = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { d.removePersistentDomain(forName: name) }
            let prefs = Prefs(defaults: d)
            prefs.servers = [ServerConfig(name: "Desk", url: "https://desk.example.ts.net")]
            prefs.sidebarMode = .agents
            let m = AppModel(prefs: prefs, connect: false)
            m.startServer = { _ in }
            m.rebuildServers()
            let s = try XCTUnwrap(m.servers.first)
            let window = Hosted.window(v.view(m, s).environment(m).environment(m.front).environment(prefs), size: CGSize(width: 1000, height: 700))
            defer { window.isHidden = true }
            let ended = v.ends ? await eventually { s.holdLeft == .zero } : await within(0.5) { s.holdLeft == .zero }
            XCTAssertEqual(ended, v.ends, v.why)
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
