import RexKit
import SwiftUI
import XCTest
@testable import Pteron

/// One pool for the app, and what each window has of its own about the panes it shows.
@MainActor
final class WindowPanesTests: XCTestCase {
    private var screens: [UIWindow] = []
    private var panesBefore = 0

    override func setUp() async throws {
        panesBefore = GhosttyRenderThread.shared.paneCount
        // The keyboard stays down: nothing here needs it.
        UserDefaults.standard.set("none", forKey: "focus")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "focus")
        for w in screens { remove(w) }
        screens = []
        let gone = await wait { GhosttyRenderThread.shared.paneCount <= self.panesBefore }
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

    /// One computer with a tab of one pane, on screen.
    private func app() throws -> (AppModel, ServerConnection) {
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "WindowPanesTests-\(UUID().uuidString)")))
        let app = AppModel(prefs: prefs, connect: false)
        let s = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                 prefs: prefs, notifier: app.notifier, deviceID: "a1b2c3d4")
        app.servers.append(s)
        s.sessions = [SessionEntry(id: "work", label: "work")]
        s.views["work"] = CloseNextTests.view("work", ["w1"], blocks: ["w1": ["b0"]])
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
}
