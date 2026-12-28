import RexKit
import SwiftUI
import XCTest
@testable import Pteron

/// One pool for the app, and what each window has of its own about the panes it shows.
@MainActor
final class WindowPanesTests: XCTestCase {
    private var screens: [UIWindow] = []
    private var panesBefore = 0
    /// UIKit may keep the last view that had the keyboard, for as long as it likes: one pane at most.
    private var paneHadKeyboard = false

    override func setUp() async throws {
        panesBefore = GhosttyRenderThread.shared.paneCount
        // The keyboard stays down: nothing here needs it.
        UserDefaults.standard.set("none", forKey: "focus")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "focus")
        for w in screens { remove(w) }
        screens = []
        let allowed = panesBefore + (paneHadKeyboard ? 1 : 0)
        paneHadKeyboard = false
        let gone = await wait { GhosttyRenderThread.shared.paneCount <= allowed }
        XCTAssertTrue(gone, "panes left behind")
    }

    @discardableResult
    private func wait(_ done: () -> Bool) async -> Bool {
        let giveUp = ContinuousClock.now + .seconds(10)
        while !done(), ContinuousClock.now < giveUp { try? await Task.sleep(for: .milliseconds(10)) }
        return done()
    }

    private func makeHost() -> TerminalHost {
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        return TerminalHost(stream: TerminalStream(control: control, sessionID: "s", blockID: "b"), sizing: .mirror,
                            fontSize: 12, theme: ThemeStore.fallback)
    }

    private func key(_ block: String, session: String = "s") -> TerminalHostPool.Key {
        TerminalHostPool.Key(server: Self.server, session: session, block: block)
    }

    private static let server = UUID()

    // MARK: Two windows

    func testTheBoardAndTheKeyListenerOfOneWindowLeaveTheOthersPanesAlone() {
        let one = WindowPanes(), two = WindowPanes(), a = makeHost(), b = makeHost()
        one.take(a, key: key("a"))
        two.take(b, key: key("b"))
        one.setCovered(true)
        one.onKeyPress = {}
        XCTAssertTrue(a.covered && a.onKeyPress != nil)
        XCTAssertFalse(b.covered || b.onKeyPress != nil)

        // The pane shows in the other window: nothing lies over it there, and its first window
        // has no more say over it.
        two.take(a, key: key("a"))
        XCTAssertFalse(a.covered || a.onKeyPress != nil)
        one.setCovered(false)
        one.setCovered(true)
        XCTAssertFalse(a.covered)
        two.setCovered(true)
        XCTAssertTrue(a.covered && b.covered)
    }

    /// A palette owes a pane the keyboard: only its own window's pane may take it. The pane keeps
    /// it when its tab moves to another session meanwhile.
    func testAnOwedKeyboardIsItsWindowsAndSurvivesAMoveOfTheTab() {
        let pool = TerminalHostPool(), one = WindowPanes(), two = WindowPanes(), a = makeHost()
        pool.add(a, for: key("a"))
        two.take(a, key: key("a"))
        one.owe(key("a"), quiet: true)
        XCTAssertNil(a.takeOwedKeyboard?(CACurrentMediaTime()))
        one.take(a, key: key("a"))
        pool.moved(server: Self.server, blocks: ["a"], from: "s", to: "s2")
        XCTAssertTrue(pool.host(for: key("a", session: "s2")) === a)
        XCTAssertEqual(a.takeOwedKeyboard?(CACurrentMediaTime()), true)
        a.evict()
    }

    // MARK: A root the system builds anew

    /// One computer with two tabs of one pane each, the first on screen.
    private func app() throws -> (AppModel, ServerConnection) {
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "WindowPanesTests-\(UUID().uuidString)")))
        let app = AppModel(prefs: prefs, connect: false)
        let s = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                 prefs: prefs, notifier: app.notifier, deviceID: "a1b2c3d4")
        app.servers.append(s)
        s.sessions = [SessionEntry(id: "work", label: "work")]
        s.views["work"] = CloseNextTests.view("work", ["w1", "w2"], blocks: ["w1": ["b0"], "w2": ["b1"]])
        s.phase = .online
        s.synced = true
        s.agentsWereRead()
        app.front.select(s, session: "work", window: "w1")
        return (app, s)
    }

    private func showRoot(_ app: AppModel) -> UIWindow {
        let w = Hosted.window(RootView().environment(app).environment(app.front).environment(app.prefs))
        screens.append(w)
        return w
    }

    private func remove(_ w: UIWindow) {
        w.isHidden = true
        w.rootViewController = nil
        w.windowScene = nil
    }

    /// The new root shows the terminal the old one had, with nothing left of what lay over it.
    func testANewRootTakesThePaneOverAsItIs() async throws {
        let (app, s) = try app()
        let key = TerminalHostPool.Key(server: s.id, session: "work", block: "b0")
        let first = showRoot(app)
        await wait { app.pool.host(for: key)?.window === first && app.front.panes != nil }
        let host = try XCTUnwrap(app.pool.host(for: key))
        host.appActiveChanged(true)
        await wait { host.isFrontPane }
        XCTAssertTrue(host.isFrontPane)
        // The board, a sheet, and the lock's cover that went while no scene was there.
        app.front.panes?.setCovered(true)
        first.rootViewController?.present(UIViewController(), animated: false)
        app.pool.setKeyBarsHidden(true)
        XCTAssertTrue(host.covered)
        remove(first)
        await wait { host.window == nil && (host.isWarm || host.isParked) }
        XCTAssertTrue(host.window == nil && (host.isWarm || host.isParked), "off screen the pane is kept, as after any tab switch")

        let second = showRoot(app)
        await wait { host.window === second }
        XCTAssertTrue(app.pool.host(for: key) === host && host.window === second, "the same terminal")
        await wait { host.isFrontPane && host.keyBar.alpha == 1 }
        XCTAssertFalse(host.covered)
        XCTAssertTrue(host.isFrontPane, "nothing lies over it any more")
        XCTAssertEqual(host.keyBar.alpha, 1)
        remove(second)
        host.evict()
    }

    /// Its session closed while no root was there to hear it: the kept pane goes with the next one.
    func testAPaneWhoseSessionClosedWithNoRootGoesWithTheNextOne() async throws {
        let (app, s) = try app()
        let gone = TerminalHostPool.Key(server: s.id, session: "closed", block: "x")
        let host = makeHost(), place = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        host.leaveTiming.settle = 0.02
        app.pool.add(host, for: gone)
        host.frame = place.bounds
        place.addSubview(host)
        host.layoutIfNeeded()
        host.removeFromSuperview()
        await wait { !(app.pool.warm + app.pool.parked).isEmpty }
        XCTAssertEqual(app.pool.warm + app.pool.parked, [gone])
        let screen = showRoot(app)
        await wait { app.pool.host(for: gone) == nil }
        XCTAssertNil(app.pool.host(for: gone))
        remove(screen)
        app.pool.evictParked()
        await wait { app.pool.host(for: .init(server: s.id, session: "work", block: "b0"))?.window == nil }
        app.pool.host(for: .init(server: s.id, session: "work", block: "b0"))?.evict()
    }

    /// As above, but the next root is there before the pane has settled off screen: it was neither
    /// parked nor warm when the root said which sessions there are.
    func testAPaneWhoseSessionClosedGoesThoughTheNextRootCameFirst() async throws {
        let (app, s) = try app()
        let gone = TerminalHostPool.Key(server: s.id, session: "closed", block: "x")
        let host = makeHost(), place = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 300))
        app.pool.add(host, for: gone)
        host.frame = place.bounds
        place.addSubview(host)
        host.layoutIfNeeded()
        // Long enough for a slow machine to show the root in.
        host.leaveTiming.settle = 4
        host.removeFromSuperview()
        let screen = showRoot(app)
        let shown = TerminalHostPool.Key(server: s.id, session: "work", block: "b0")
        await wait { app.pool.host(for: shown)?.window === screen && app.front.panes != nil }
        XCTAssertTrue(app.pool.host(for: shown)?.window === screen)
        XCTAssertTrue(app.pool.host(for: gone) === host && !host.isWarm && !host.isParked, "still in its grace period")
        await wait { app.pool.host(for: gone) == nil }
        XCTAssertNil(app.pool.host(for: gone), "dropped, not kept")
        XCTAssertFalse(host.isWarm || host.isParked)
        remove(screen)
        app.pool.host(for: shown)?.evict()
        host.evict()
    }

    // MARK: A kept pane and its view

    /// The pane a root showed is kept when the root goes. It holds nothing of that root, and through
    /// it the app: once nobody else has the app, all of it goes, with no pane let go by hand.
    func testAKeptPaneKeepsNeitherItsRootNorTheApp() async throws {
        try await aKeptPaneLetsTheAppGo(rootGoesFirst: true)
    }

    /// As above, but the root is still there while the pane settles, as under a full-screen cover:
    /// the pane is in its view then, and only later without one.
    func testAPaneKeptInItsViewLetsTheAppGoWithTheRoot() async throws {
        try await aKeptPaneLetsTheAppGo(rootGoesFirst: false)
    }

    private func aKeptPaneLetsTheAppGo(rootGoesFirst: Bool) async throws {
        weak var app: AppModel?
        weak var pool: TerminalHostPool?
        weak var pane: TerminalHost?
        do {
            let (made, s) = try self.app()
            let key = TerminalHostPool.Key(server: s.id, session: "work", block: "b0")
            let screen = showRoot(made)
            await wait { made.pool.host(for: key)?.window === screen && made.pool.host(for: key)?.onSwipe != nil }
            let host = try XCTUnwrap(made.pool.host(for: key))
            XCTAssertTrue(host.window === screen && host.onSwipe != nil && host.onFocus != nil)
            // Its delayed give-back holds the pane that long, whatever became of the rest.
            host.leaveTiming.claimGrace = 1
            let root = rootGoesFirst ? nil : screen.rootViewController
            if rootGoesFirst { remove(screen) } else { screen.rootViewController = nil }
            await wait { host.isWarm || host.isParked }
            XCTAssertTrue(host.isWarm || host.isParked, "the pool keeps it")
            if let root {
                XCTAssertTrue(host.superview != nil && host.isDescendant(of: root.view), "still in its place")
                remove(screen)
            }
            (app, pool, pane) = (made, made.pool, host)
        }
        await wait { app == nil && pool == nil && pane == nil }
        XCTAssertNil(app)
        XCTAssertNil(pool)
        XCTAssertNil(pane)
    }

    /// A pane that settled off screen answers taps and swipes again when it is back: in the view
    /// that had it, as after a full-screen cover, and in another root's.
    func testAPaneThatComesBackHasItsViewsCallbacksAgain() async throws {
        let (app, s) = try app()
        let key = TerminalHostPool.Key(server: s.id, session: "work", block: "b0")
        let first = showRoot(app)
        await wait { app.pool.host(for: key)?.window === first && app.pool.host(for: key)?.onSwipe != nil }
        let host = try XCTUnwrap(app.pool.host(for: key))
        XCTAssertTrue(host.onFocus != nil && host.onSwipe != nil)

        let root = first.rootViewController
        first.rootViewController = nil
        await wait { host.isWarm || host.isParked }
        XCTAssertTrue(host.isWarm || host.isParked)
        XCTAssertTrue(host.onFocus == nil && host.onSwipe == nil, "off screen it has no view's")
        first.rootViewController = root
        await wait { host.window === first && host.onSwipe != nil }
        XCTAssertTrue(host.window === first)
        XCTAssertTrue(host.onFocus != nil && host.onSwipe != nil, "back in the same view")

        remove(first)
        await wait { host.isWarm || host.isParked }
        XCTAssertTrue(host.onFocus == nil && host.onSwipe == nil)
        let second = showRoot(app)
        await wait { host.window === second && host.onSwipe != nil }
        XCTAssertTrue(host.window === second)
        XCTAssertTrue(host.onFocus != nil && host.onSwipe != nil, "in the next root's")
        remove(second)
        host.evict()
    }

    // MARK: The palette's root

    private func letPanesHaveTheKeyboard() throws {
        UserDefaults.standard.removeObject(forKey: "focus")
        try XCTSkipUnless(UIApplication.shared.applicationState == .active, "the test host is not in the foreground")
        paneHadKeyboard = true
    }

    private final class Old {
        weak var panes: WindowPanes?
        init(_ p: WindowPanes?) { panes = p }
    }

    // MARK: The palette's hand-over when the root goes

    private typealias Tab = (window: String, key: TerminalHostPool.Key)

    private func tabs(_ s: ServerConnection) -> [Tab] {
        [("w1", "b0"), ("w2", "b1")].map { ($0, TerminalHostPool.Key(server: s.id, session: "work", block: $1)) }
    }

    /// The tab's pane once `screen` shows it. The pool is asked each time: a pane that never came
    /// on screen may be made anew.
    private func shown(_ t: Tab, in screen: UIWindow, _ app: AppModel) async throws -> TerminalHost {
        await wait { app.pool.host(for: t.key)?.window === screen && app.pool.host(for: t.key)?.isActive == true }
        let host = try XCTUnwrap(app.pool.host(for: t.key))
        XCTAssertTrue(host.window === screen && host.isActive)
        // Without one, a pane takes the keyboard only if it had it or is owed it.
        host.hardwareKeyboard = { false }
        // Its delayed give-back holds the pane that long after it left the screen.
        host.leaveTiming.claimGrace = 1
        return host
    }

    /// A root with the keyboard in the first tab's pane, the palette opened on it, the other tab's
    /// pane picked, and the root gone before that pane showed. What is left of the root shows in its
    /// panes' object, which it owns.
    private func pickAndLoseTheRoot(_ app: AppModel, _ s: ServerConnection, from: Tab, to: Tab) async throws -> Old {
        let last = Old(app.front.panes), screen = showRoot(app)
        await wait { app.front.panes != nil && app.front.panes !== last.panes }
        let host = try await shown(from, in: screen, app)
        host.retakeKeyboard(.shown)
        await wait { host.keyboardUp }
        try XCTSkipUnless(host.keyboardUp, "the test host gave no first responder")
        app.front.palette.open(.anything, target: GoToTarget(serverID: s.id, sessionID: "work", windowID: from.window, blockID: from.key.block))
        await wait { app.front.goTo?.field?.isFirstResponder == true }
        XCTAssertEqual(app.front.goTo?.field?.isFirstResponder, true)
        app.front.palette.close(.other(to.key))
        app.front.openPane(s, session: "work", window: to.window, block: to.key.block)
        let old = Old(app.front.panes)
        remove(screen)
        XCTAssertTrue(app.front.palette.padHold.active, "the hand-over is under way")
        XCTAssertNotEqual(app.pool.host(for: to.key)?.term.isFirstResponder, true)
        return old
    }

    /// The last root can stay a while after its window went. The ones before it don't, so what is
    /// left never adds up.
    func testOfFiveRootsThatWentAsThePaletteClosedOneIsLeftAtMost() async throws {
        try letPanesHaveTheKeyboard()
        let (app, s) = try app()
        // A slow machine may take longer to show the next root.
        app.front.owedKeyboard.lifetime = 30
        let tabs = tabs(s)
        var old: [Old] = []
        for n in 0..<5 { old.append(try await pickAndLoseTheRoot(app, s, from: tabs[n % 2], to: tabs[(n + 1) % 2])) }
        await wait { old.count { $0.panes != nil } <= 1 }
        XCTAssertLessThanOrEqual(old.count { $0.panes != nil }, 1)
        for t in tabs { app.pool.host(for: t.key)?.evict() }
    }

    func testAPickedPaneGetsItsKeyboardInTheNextRoot() async throws {
        try letPanesHaveTheKeyboard()
        let (app, s) = try app()
        // A slow machine may take longer to show the next root.
        app.front.owedKeyboard.lifetime = 30
        let tabs = tabs(s)
        _ = try await pickAndLoseTheRoot(app, s, from: tabs[0], to: tabs[1])
        let picked = try await shown(tabs[1], in: showRoot(app), app)
        await wait { picked.term.isFirstResponder }
        XCTAssertTrue(picked.keyboardUp, "the keyboard, shown as it was")
        XCTAssertNotEqual(app.pool.host(for: tabs[0].key)?.term.isFirstResponder, true)
        await wait { !app.front.palette.padHold.active }
        XCTAssertFalse(app.front.palette.padHold.active, "the pane that took it ended the hold")
        for w in screens { remove(w) }
        await wait { picked.isWarm || picked.isParked }
        for t in tabs { app.pool.host(for: t.key)?.evict() }
    }
}
