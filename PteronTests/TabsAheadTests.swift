@_spi(Bench) @testable import RexKit
import XCTest
@testable import Pteron

/// The tabs of the open session are loaded before they are opened (`TabsAhead`), against a server that never answers a
/// load: what is asked for, and what ends it.
@MainActor
final class TabsAheadTests: XCTestCase {
    private var window: UIWindow!
    private var panes = PaneBaseline()
    private var rig: ServerEventsTests.Rig!
    private var ahead: TabsAhead!
    private var time: TimeInterval = 1000
    private var pool: TerminalHostPool { rig.model.pool }

    override func setUp() async throws {
        panes = PaneBaseline()
        time = 1000
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 600))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.isHidden = false
    }

    override func tearDown() async throws {
        for view in window.subviews {
            (view as? TerminalHost)?.evict()
            view.removeFromSuperview()
        }
        if let rig {
            rig.model.pool.evictParked()
            rig.stop()
        }
        (rig, ahead) = (nil, nil)
        window.isHidden = true
        window = nil
        let gone = await panes.cleared()
        XCTAssertTrue(gone, "LEAKCHECK \(name): \(panes.left) panes left")
    }

    private func key(_ block: String) -> TerminalHostPool.Key { .init(server: rig.server.id, session: "session:1", block: "block:\(block)") }

    /// Session 1 with its first tab on screen and current, and `tabs` beside it.
    private func open(_ tabs: [String], slow: Bool = false) async throws {
        rig = try await ServerEventsTests.Rig(revision: 24)
        rig.fake.reply("data.connect", FakeRexServer.Reply.none)
        if slow { rig.on3G() }
        await rig.connect()
        await rig.setTabs(tabs)
        rig.model.servers.append(rig.server)
        rig.model.front.selection = Selection(serverID: rig.server.id, sessionID: "session:1", windowID: "window:1")
        pool.power = { (lowPower: false, hot: false) }
        let link = ScriptedEchoLink(writeDelay: .zero) { _ in await Task.yield() }
        let stream = link.stream(control: rig.server.control, sessionID: "session:1", blockID: "block:1a", echoGate: nil)
        let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        host.hardwareKeyboard = { true }
        pool.add(host, for: key("1a"))
        host.frame = window.bounds
        window.addSubview(host)
        host.layoutIfNeeded()
        await wait("the pane on screen") { stream.isCurrent && host.hasScreen }
        ahead = TabsAhead(model: rig.model)
        ahead.now = { [unowned self] in time }
        XCTAssertEqual(rig.server.control.linkIsSlow, slow)
    }

    private var loading: Set<String> { Set(pool.ahead.map(\.block)) }

    private func look(after seconds: TimeInterval = 0) {
        time += seconds
        ahead.look()
    }

    func testAFastLinkLoadsTheActivePaneOfEachTabOfTheOpenSession() async throws {
        try await open(["7", "8", "9"])
        look()
        XCTAssertEqual(loading, ["block:7", "block:8", "block:9"], "not the split beside the one on screen, and no other session")
        await wait("their tickets") { self.rig.fake.count("data.connect") == 3 }
        rig.model.front.selection = Selection(serverID: rig.server.id, sessionID: "session:2", windowID: "window:2")
        look()
        XCTAssertEqual(loading, [], "they go with their session")
    }

    func testASlowLinkLoadsTwo() async throws {
        try await open(["7", "8", "9"], slow: true)
        look()
        XCTAssertEqual(loading, ["block:7", "block:8"])
        XCTAssertTrue(ahead.wantsLink(of: rig.server), "the computer's own reads wait")
    }

    /// The cut comes in the turn of the key, and the wait after it is longer each time.
    func testAKeyEndsTheLoadsOfASlowLinkAndTheyWaitLongerEachTime() async throws {
        try await open(["7", "8", "9"], slow: true)
        look()
        ahead.typed(on: rig.server)
        XCTAssertEqual(loading, [])
        look(after: 9)
        XCTAssertEqual(loading, [], "10 s without a key")
        ahead.typed(on: rig.server)
        look(after: 9)
        XCTAssertEqual(loading, [], "counted from the last one")
        look(after: 2)
        XCTAssertEqual(loading, ["block:7", "block:8"])
        ahead.typed(on: rig.server)
        look(after: 11)
        XCTAssertEqual(loading, [], "30 s now")
        look(after: 20)
        XCTAssertEqual(loading, ["block:7", "block:8"], "a load that typing cut is no try of its pane")
    }

    /// An agent is read with the keyboard up, and the next tab opened from there.
    func testTheKeyboardAndComposeHoldNothingBack() async throws {
        try await open(["7", "8"], slow: true)
        let host = try XCTUnwrap(pool.shown.first)
        host.composeSlot.open = true
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        look()
        XCTAssertEqual(loading, ["block:7", "block:8"])
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        XCTAssertEqual(loading, ["block:7", "block:8"])
    }

    func testNothingStartsWithinThreeSecondsOfAKeyOnASlowLink() async throws {
        try await open(["7"], slow: true)
        // No look before the key.
        ahead.typed(on: rig.server)
        look(after: 2.9)
        XCTAssertEqual(loading, [])
        look(after: 0.2)
        XCTAssertEqual(loading, ["block:7"])
    }

    /// The other half of a split, or a pane in another window.
    func testEveryPaneOnScreenIsCurrentFirst() async throws {
        try await open(["7"])
        // No look before the other pane is there loads anything.
        ahead.touched()
        let link = ScriptedEchoLink(writeDelay: .zero) { _ in await Task.yield() }
        let other = TerminalHost(stream: link.stream(control: rig.server.control, sessionID: "session:1", blockID: "block:1b", echoGate: nil),
                                 sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        pool.add(other, for: key("1b"))
        other.frame = window.bounds
        window.addSubview(other)
        other.layoutIfNeeded()
        await wait("the other pane") { other.stream.isCurrent && other.hasScreen }
        other.stream.fence.raise(exact: true)
        look(after: 2)
        XCTAssertEqual(loading, [])
        other.stream.fence.arrived()
        await wait("it to be current again") { other.stream.isCurrent }
        look()
        XCTAssertEqual(loading, ["block:7"])
    }

    func testAKeyOnAFastLinkEndsNothing() async throws {
        try await open(["7"])
        look()
        ahead.typed(on: rig.server)
        XCTAssertEqual(loading, ["block:7"])
    }

    /// The tab that is tapped goes on with its load. Nothing else loads beside it.
    func testATapOnALoadingTabEndsTheOtherLoads() async throws {
        try await open(["7", "8", "9"], slow: true)
        look()
        let tapped = try XCTUnwrap(pool.hostToShow(for: key("7")))
        tapped.frame = window.bounds
        window.addSubview(tapped)
        XCTAssertEqual(loading, [])
        XCTAssertTrue(pool.host(for: key("7")) === tapped)
        XCTAssertFalse(tapped.stream.isParked)
        XCTAssertNil(pool.hostToShow(for: key("8")))
        look(after: 5)
        XCTAssertEqual(loading, [], "the tapped one isn't current yet")
    }

    /// Each switch cuts the loads, and none of them is a try. The next ones wait until the tab has been current for a second.
    func testThreeQuickSwitchesTakeNoTry() async throws {
        try await open(["7", "8"], slow: true)
        pool.onShows?(key("1a"))
        look(after: 2)
        look(after: 2)
        XCTAssertEqual(loading, ["block:7", "block:8"])
        for n in 1...3 {
            pool.onShows?(key("1a"))
            XCTAssertEqual(loading, [], "switch \(n)")
            look()
            look(after: 0.9)
            XCTAssertEqual(loading, [], "switch \(n), within the second")
            look(after: 0.2)
            XCTAssertEqual(loading, ["block:7", "block:8"], "after switch \(n)")
        }
    }

    private func view(_ block: String) throws -> PaneHostView.Container {
        let c = PaneHostView.Container(try XCTUnwrap(pool.hostToShow(for: key(block))), key: key(block), pool: pool)
        pool.attach(c)
        return c
    }
    private func select(_ tab: String) {
        rig.model.front.selection = Selection(serverID: rig.server.id, sessionID: "session:1", windowID: "window:\(tab)")
    }

    /// The selection changes first, then the tab's view is made, and then it comes into the window. The pane leaves the
    /// tabs that are loaded ahead with the first.
    func testALookAsATabIsOpenedLeavesItsPane() async throws { try await opens(slow: false) }
    func testALookAsATabIsOpenedOnASlowLinkLeavesItsPane() async throws { try await opens(slow: true) }

    private func opens(slow: Bool) async throws {
        try await open(["7", "8", "9"], slow: slow)
        look()
        let host = try XCTUnwrap(pool.hostToShow(for: key("7")))
        await wait("its ticket") { self.rig.fake.count("data.connect") > 0 }
        select("7")
        let c = try view("7")
        look()
        XCTAssertTrue(pool.hostToShow(for: key("7")) === host)
        ahead.typed(on: rig.server)
        XCTAssertTrue(pool.hostToShow(for: key("7")) === host, "and a key")
        c.frame = window.bounds
        window.addSubview(c)
        XCTAssertTrue(pool.host(for: key("7")) === host && !host.stream.isParked && host.stream.wasShown)
        c.removeFromSuperview()
        pool.detach(c)
    }

    /// Each view is made before the one before it came into the window.
    func testThreeSwitchesInOneMomentLeaveNothingBehind() async throws {
        try await open(["7", "8", "9"])
        look()
        XCTAssertEqual(loading, ["block:7", "block:8", "block:9"])
        var views: [PaneHostView.Container] = []
        for tab in ["7", "8", "9"] {
            select(tab)
            views.append(try view(tab))
            look()
        }
        for (c, tab) in zip(views, ["7", "8", "9"]) { XCTAssertTrue(pool.hostToShow(for: key(tab)) === c.host) }
        let last = views.removeLast()
        last.frame = window.bounds
        window.addSubview(last)
        for c in views { pool.detach(c) }
        look()
        XCTAssertEqual(loading.subtracting(["block:1a"]), ["block:7", "block:8"], "they are ahead again, and load once")
        await wait("their tickets") { self.rig.fake.count("data.connect") >= 3 }
        XCTAssertEqual(rig.fake.count("data.connect"), 3)
        rig.model.front.selection = Selection(serverID: rig.server.id, sessionID: "session:2", windowID: "window:2")
        look()
        XCTAssertEqual(loading, [], "and go with their session")
        last.removeFromSuperview()
        pool.detach(last)
    }

    func testWhatSwitchesCutCountsAsData() async throws {
        try await open(["7"], slow: true)
        pool.expensiveNetwork = { true }
        for _ in 0..<3 {
            look(after: 2)
            look(after: 2)
            XCTAssertEqual(loading, ["block:7"])
            pool.onUnseenBytes?(key("7"), 7 << 19, false)
            pool.onShows?(key("1a"))
        }
        look(after: 2)
        look(after: 2)
        XCTAssertEqual(loading, [], "11 MB came, and all of it was lost")
        XCTAssertTrue(pool.unseenSpent)
    }

    /// What loads may be what the pane on screen waits behind.
    func testAPaneThatFallsBehindBesideTheLoadsHasTenSecondsWithout() async throws {
        try await open(["7"], slow: true)
        look()
        let stream = try XCTUnwrap(pool.shown.first).stream
        stream.fence.raise(exact: true)
        look()
        XCTAssertEqual(loading, [])
        stream.fence.arrived()
        await wait("it to be current again") { stream.isCurrent }
        look(after: 9)
        XCTAssertEqual(loading, [])
        look(after: 2)
        XCTAssertEqual(loading, ["block:7"])
    }

    func testAMemoryWarningKeepsLoadsAwayForAWhile() async throws {
        try await open(["7"])
        look()
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertEqual(loading, [])
        look(after: 60)
        XCTAssertEqual(loading, [])
        look(after: 600)
        XCTAssertEqual(loading, ["block:7"])
    }

    /// Everything off screen counts, and then nothing off screen streams, warm panes neither.
    func testTheHoursDataOnAPaidNetworkIsAnEnd() async throws {
        try await open(["7"])
        pool.expensiveNetwork = { true }
        look()
        XCTAssertEqual(loading, ["block:7"])
        pool.onUnseenBytes?(key("7"), 11 << 20, false)
        look()
        XCTAssertEqual(loading, [], "a load that isn't whole is lost")
        XCTAssertTrue(pool.unseenSpent)
        look(after: 1800)
        XCTAssertEqual(loading, [])
        look(after: 1900)
        XCTAssertFalse(pool.unseenSpent)
        XCTAssertEqual(loading, ["block:7"])
    }

    func testALinkThatBringsTooLittleGetsNoMoreLoads() async throws {
        try await open(["7", "8", "9"], slow: true)
        look()
        look(after: 11)
        XCTAssertEqual(loading, [], "nothing came in 11 s")
        look(after: 100)
        XCTAssertEqual(loading, [])
        XCTAssertFalse(ahead.wantsLink(of: rig.server))
    }

    func testOneThatWritesTooMuchIsSetAsideForGood() async throws {
        try await open(["7"])
        let source = GhosttyCore(cols: 40, rows: 10)
        source.feed(Array("$ ".utf8))
        source.sync()
        let link = ScriptedEchoLink(writeDelay: .zero, opening: [UInt8](try XCTUnwrap(source.encodeSnapshot())) + ScriptedEchoLink.resize(cols: 40, rows: 10))
        pool.openAhead(key("7")) {
            TerminalHost(stream: link.stream(control: rig.server.control, sessionID: "session:1", blockID: "block:7", echoGate: nil),
                         sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        }
        let host = try XCTUnwrap(pool.hostToShow(for: key("7")))
        await wait("its screen") { host.hasScreen }
        // 200 KB each second for a little over the two seconds that count.
        try await wait("it to park", after: {
            link.deliver([UInt8](repeating: 0x61, count: 200 * 1024))
            try await Task.sleep(for: .seconds(1))
        }) { host.isParked }
        look(after: 5)
        XCTAssertTrue(host.isParked)
        XCTAssertEqual(loading, ["block:7"], "its screen is still here")
    }

    func testWithoutAConnectionNothingIsDialled() async throws {
        try await open(["7"])
        rig.server.stop()
        await wait("the connection to go") { self.rig.server.control.state != .connected }
        look()
        XCTAssertEqual(loading, [])
        XCTAssertEqual(rig.fake.count("data.connect"), 0)
    }
}
