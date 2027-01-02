@_spi(Bench) @testable import RexKit
import SwiftUI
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
        let (host, _) = scripted("1a")
        pool.add(host, for: key("1a"))
        enter(host)
        await wait("the pane on screen") { host.stream.isCurrent && host.hasScreen }
        ahead = TabsAhead(model: rig.model)
        ahead.now = { [unowned self] in time }
        XCTAssertEqual(rig.server.control.linkIsSlow, slow)
    }

    /// A terminal on a link of the test's own. Without `opening` its screen comes when the test delivers it.
    private func scripted(_ block: String, opening: [UInt8] = ScriptedEchoLink.resize(cols: 80, rows: 24)) -> (TerminalHost, ScriptedEchoLink) {
        let link = ScriptedEchoLink(writeDelay: .zero, opening: opening) { _ in await Task.yield() }
        let stream = link.stream(control: rig.server.control, sessionID: "session:1", blockID: key(block).block, echoGate: nil)
        let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        host.hardwareKeyboard = { true }
        return (host, link)
    }

    private func enter(_ host: TerminalHost) {
        host.frame = window.bounds
        window.addSubview(host)
        host.layoutIfNeeded()
    }

    /// A pane that is loaded ahead and whole, on a link of the test's own.
    private func whole(_ block: String) async throws -> TerminalHost {
        let source = GhosttyCore(cols: 80, rows: 24)
        source.feed(Array("$ ".utf8))
        source.sync()
        let (host, _) = scripted(block, opening: [UInt8](try XCTUnwrap(source.encodeSnapshot())) + ScriptedEchoLink.resize(cols: 80, rows: 24))
        pool.openAhead(key(block)) { host }
        await wait("the screen of \(block)") { host.hasScreen }
        return host
    }

    private var loading: Set<String> { Set(pool.ahead.map(\.block)) }

    /// What was told in this turn is done.
    private func settle() async { try? await Task.sleep(for: .milliseconds(60)) }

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

    func testASlowLinkLoadsOne() async throws {
        try await open(["7", "8", "9"], slow: true)
        look()
        XCTAssertEqual(loading, ["block:7"])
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
        XCTAssertEqual(loading, ["block:7"])
        ahead.typed(on: rig.server)
        look(after: 11)
        XCTAssertEqual(loading, [], "30 s now")
        look(after: 20)
        XCTAssertEqual(loading, ["block:7"], "a load that typing cut is no try of its pane")
    }

    /// An agent is read with the keyboard up, and the next tab opened from there.
    func testTheKeyboardAndComposeHoldNothingBack() async throws {
        try await open(["7", "8"], slow: true)
        let host = try XCTUnwrap(pool.shown.first)
        host.composeSlot.open = true
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        look()
        XCTAssertEqual(loading, ["block:7"])
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        XCTAssertEqual(loading, ["block:7"])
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

    /// The tab that is tapped goes on with its load. Nothing else begins beside it.
    func testATapOnALoadingTabGoesOnAlone() async throws {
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

    /// A cold tab takes the place of the one on screen, and nothing that is ahead. That ends the loads, and is no reason
    /// to wait any longer than until it has been current for a second.
    func testASwitchToAColdTabIsNoPaneThatFellBehind() async throws {
        try await open(["7", "8"], slow: true)
        look()
        XCTAssertEqual(loading, ["block:7"])
        let before = try XCTUnwrap(pool.shown.first), (cold, link) = scripted("8", opening: [])
        pool.add(cold, for: key("8"))
        select("8")
        before.removeFromSuperview()
        enter(cold)
        look()
        XCTAssertEqual(loading, [])
        XCTAssertFalse(ahead.wantsLink(of: rig.server), "nothing can begin beside a pane without a screen")
        await wait("its socket") { link.isOpen && cold.stream.isLive }
        link.deliver(ScriptedEchoLink.resize(cols: 80, rows: 24))
        await wait("its screen") { cold.stream.isCurrent && cold.hasScreen }
        look()
        look(after: 0.9)
        XCTAssertEqual(loading, [], "within the second")
        look(after: 0.2)
        XCTAssertEqual(loading, ["block:7"])
        before.evict()
    }

    private func view(_ block: String) throws -> PaneHostView.Container {
        let c = PaneHostView.Container(try XCTUnwrap(pool.hostToShow(for: key(block))), key: key(block), pool: pool)
        pool.attach(c)
        return c
    }

    private func select(_ tab: String) {
        rig.model.front.selection = Selection(serverID: rig.server.id, sessionID: "session:1", windowID: "window:\(tab)")
    }

    /// The selection changes first, and whoever loads panes looks before the tab's view is made and before it comes into
    /// the window. The pane leaves the tabs that are loaded ahead with the first.
    func testALookAsATabIsOpenedLeavesItsPane() async throws { try await opens(slow: false) }
    func testALookAsATabIsOpenedOnASlowLinkLeavesItsPane() async throws { try await opens(slow: true) }

    private func opens(slow: Bool) async throws {
        try await open(["7", "8", "9"], slow: slow)
        look()
        let host = try XCTUnwrap(pool.hostToShow(for: key("7")))
        await wait("its ticket") { self.rig.fake.count("data.connect") > 0 }
        select("7")
        look()
        XCTAssertTrue(pool.hostToShow(for: key("7")) === host)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertTrue(pool.hostToShow(for: key("7")) === host, "nor does the system take it")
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

    /// What came of a pane, as its stream tells it.
    private func brings(_ block: String, _ count: Int, output: Bool = false) {
        pool.hostToShow(for: key(block))?.onUnseenBytes?(count, output)
    }

    func testWhatTypingCutsCountsAsData() async throws {
        try await open(["7"], slow: true)
        pool.expensiveNetwork = { true }
        for _ in 0..<3 {
            look(after: 61)
            XCTAssertEqual(loading, ["block:7"])
            brings("7", 7 << 19)
            ahead.typed(on: rig.server)
            XCTAssertEqual(loading, [])
        }
        look(after: 61)
        XCTAssertEqual(loading, [], "11 MB came, and all of it was lost")
        look(after: 3600)
        XCTAssertEqual(loading, ["block:7"])
    }

    /// What loads may be what the pane on screen waits behind. It says so itself.
    func testAPaneThatFallsBehindBesideTheLoadsHasTenSecondsWithout() async throws {
        try await open(["7"], slow: true)
        look()
        XCTAssertEqual(loading, ["block:7"])
        let stream = try XCTUnwrap(pool.shown.first).stream
        stream.fence.raise(exact: true)
        await settle()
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

    /// The cap is for what nobody opened. A pane the person was at streams on.
    func testTheHoursDataOnAPaidNetworkIsAnEndForPanesAheadOnly() async throws {
        try await open(["7", "8"])
        pool.expensiveNetwork = { true }
        let (visited, _) = scripted("8")
        visited.leaveTiming.settle = 0.02
        pool.add(visited, for: key("8"))
        enter(visited)
        await wait("the visit") { visited.stream.isCurrent }
        visited.removeFromSuperview()
        await wait("it to stream off screen") { visited.isWarm }
        look(after: 2)
        XCTAssertEqual(loading, ["block:7"])
        brings("7", 11 << 20)
        look()
        XCTAssertEqual(loading, [], "a load that isn't whole is lost")
        pool.settleWarm()
        XCTAssertTrue(visited.isWarm && visited.stream.isLive)
        look(after: 1800)
        XCTAssertEqual(loading, [])
        look(after: 1900)
        XCTAssertEqual(loading, ["block:7"])
    }

    /// The link is judged by what it brings once it brings something, and not by the time a ticket takes.
    func testALinkThatBringsTooLittleGetsNoMoreLoadsUntilItIsFast() async throws {
        try await open(["7", "8", "9"], slow: true)
        look()
        look(after: 12)
        XCTAssertEqual(loading, ["block:7"], "its ticket took 12 s")
        brings("7", 1000)
        time += 11
        brings("7", 1000)
        await settle()
        XCTAssertEqual(loading, [], "2 KB in 11 s")
        look(after: 100)
        XCTAssertEqual(loading, [])
        XCTAssertFalse(ahead.wantsLink(of: rig.server))
        rig.on3G(false)
        rig.server.control.measureForTesting(0.02)
        XCTAssertFalse(rig.server.control.linkIsSlow)
        look()
        XCTAssertEqual(loading, ["block:7", "block:8", "block:9"])
    }

    /// A load without a byte holds the one place no longer than 20 s, and no more than twice.
    func testALoadThatBringsNothingEndsByItself() async throws {
        try await open(["7"], slow: true)
        for attempt in 1...2 {
            look(after: 2)
            XCTAssertEqual(loading, ["block:7"])
            await wait("ticket \(attempt)") { self.rig.fake.count("data.connect") == attempt }
            look(after: 17)
            XCTAssertEqual(loading, ["block:7"])
            look(after: 4)
            XCTAssertEqual(loading, [], "attempt \(attempt)")
            await wait("the place to be free") { !self.ahead.wantsLink(of: self.rig.server) || attempt == 1 && !self.loading.isEmpty }
        }
        look(after: 100)
        XCTAssertEqual(loading, [])
        XCTAssertEqual(rig.fake.count("data.connect"), 2)
    }

    /// Low Power Mode as the background, memory, a lost connection and another computer: the pane isn't to blame.
    func testWhatThePhoneEndsIsNoTry() async throws {
        try await open(["7"])
        for n in 1...4 {
            look()
            XCTAssertEqual(loading, ["block:7"], "time \(n)")
            pool.power = { (lowPower: true, hot: false) }
            pool.settleWarm()
            XCTAssertEqual(loading, [])
            await settle()
            pool.power = { (lowPower: false, hot: false) }
        }
    }

    /// Its screen came each time, and then its stream ended for good.
    func testAPaneWhoseStreamIsLostTwiceIsLeftAlone() async throws {
        try await open(["7"])
        for _ in 1...2 {
            // Nothing begins by itself in this moment.
            ahead.touched()
            let host = try await whole("7")
            host.stream.moved(to: "other")
            await wait("it to go") { self.pool.hostToShow(for: self.key("7")) == nil }
            await settle()
        }
        look(after: 5)
        XCTAssertEqual(loading, [])
    }

    /// 30 KB in 30 s for all of them on a slow link: the loudest waits until it is opened.
    func testOnASlowLinkTheLoudestOfThoseAheadIsSetAside() async throws {
        try await open(["7", "8"], slow: true)
        ahead.touched()
        let a = try await whole("7"), b = try await whole("8")
        brings("7", 20 << 10, output: true)
        brings("8", 9 << 10, output: true)
        await settle()
        XCTAssertFalse(a.isParked || b.isParked)
        brings("8", 2 << 10, output: true)
        await settle()
        XCTAssertTrue(a.isParked)
        XCTAssertFalse(b.isParked)
        look(after: 60)
        XCTAssertTrue(a.isParked, "it goes on for nobody")
        XCTAssertEqual(loading, ["block:7", "block:8"], "its screen is still here")
    }

    /// The cooldown belongs to the computer's connection.
    func testALookAtAnotherComputerDoesNotShortenTheWaitAfterTyping() async throws {
        try await open(["7"], slow: true)
        look()
        ahead.typed(on: rig.server)
        rig.model.front.selection = Selection(serverID: UUID(), sessionID: "session:9", windowID: "window:9")
        look()
        select("1")
        look()
        look(after: 5)
        XCTAssertEqual(loading, [])
        look(after: 6)
        XCTAssertEqual(loading, ["block:7"])
    }

    /// SwiftUI makes views it never puts into a window. The pane stays one nobody has seen, and nothing keeps it.
    func testAViewInNoWindowDoesNothingToAPaneAhead() async throws {
        try await open(["7"], slow: true)
        look()
        let host = try XCTUnwrap(pool.hostToShow(for: key("7")))
        let view = PaneHostView(server: rig.server, sessionID: "session:1", blockID: "block:7", active: true, onFocus: {})
        // It is made together with the pane's view.
        let made = Made()
        let page = UIHostingController(rootView: ZStack { view; made }.environment(rig.model.prefs).environment(pool))
        page.view.frame = window.bounds
        _ = page.sizeThatFits(in: window.bounds.size)
        page.view.layoutIfNeeded()
        XCTAssertGreaterThan(made.count.value, 0)
        XCTAssertNil(page.view.window)
        XCTAssertNil(host.superview)
        XCTAssertFalse(host.isActive)
        XCTAssertEqual(loading, ["block:7"])
        ahead.typed(on: rig.server)
        XCTAssertNil(pool.hostToShow(for: key("7")))
        window.addSubview(page.view)
        page.view.layoutIfNeeded()
        let shown = try XCTUnwrap(pool.host(for: key("7")))
        XCTAssertTrue(shown.window === window && shown.isActive && shown.stream.wasShown)
        page.view.removeFromSuperview()
        shown.evict()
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

/// A view of UIKit's that counts how often SwiftUI makes it.
private struct Made: UIViewRepresentable {
    final class Count { var value = 0 }
    let count = Count()

    func makeUIView(context: Context) -> UIView {
        count.value += 1
        return UIView()
    }

    func updateUIView(_ view: UIView, context: Context) {}
}
