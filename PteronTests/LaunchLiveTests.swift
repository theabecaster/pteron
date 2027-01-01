import XCTest
@testable import Pteron
@testable import RexKit

/// When the launch's splash is told that the tab under it is live.
@MainActor
final class LaunchLiveTests: XCTestCase {
    private var window: UIWindow!
    private var panes = PaneBaseline()
    private var hosts: [TerminalHost] = []

    override func setUp() async throws {
        panes = PaneBaseline()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 600))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.isHidden = false
    }

    override func tearDown() async throws {
        for h in hosts {
            h.evict()
            h.removeFromSuperview()
        }
        hosts = []
        window.isHidden = true
        window = nil
        let gone = await panes.cleared()
        XCTAssertTrue(gone, "LEAKCHECK \(name): \(panes.left) panes left")
    }

    @MainActor
    private struct Rig {
        let app: AppModel
        let server: ServerConnection
        let panes: WindowPanes
        var w: WindowModel { app.front }
        func sel(_ tab: String) -> Selection { Selection(serverID: server.id, sessionID: "work", windowID: tab) }
    }

    /// A launch with the tab `w1` on screen and no pane yet.
    private func rig(lock: AppLock? = nil) throws -> Rig {
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "LaunchLiveTests-\(UUID().uuidString)")))
        let app = AppModel(prefs: prefs, connect: false, lock: lock)
        let s = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                 prefs: prefs, notifier: app.notifier, deviceID: "a1b2c3d4")
        app.servers.append(s)
        s.sessions = [SessionEntry(id: "work", label: "work")]
        s.views["work"] = CloseNextTests.view("work", ["w1", "w2"])
        s.phase = .online
        s.synced = true
        app.front.selection = Selection(serverID: s.id, sessionID: "work", windowID: "w1")
        let panes = WindowPanes()
        app.front.panes = panes
        return Rig(app: app, server: s, panes: panes)
    }

    private static let welcome: [UInt8] = [0x81] + [UInt8](repeating: 0xAB, count: 16) + [0, 0, 0] + [0x60, 0xEA, 0, 0] + [7, 0, 0, 0, 0, 0, 0, 0]

    /// A pane on screen with a screen of its own, its stream live and still behind its fence.
    private func pane(_ r: Rig, _ block: String = "bw1") async throws -> TerminalHost {
        let stream = TerminalStream(control: r.server.control, sessionID: "work", blockID: block)
        let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        hosts.append(host)
        let key = TerminalHostPool.Key(server: r.server.id, session: "work", block: block)
        r.app.pool.add(host, for: key)
        r.panes.take(host, key: key)
        host.frame = window.bounds
        window.addSubview(host)
        host.layoutIfNeeded()
        await wait("the stream's start") { stream.gen > 0 && stream.isFenced }
        try stream.acceptWelcome(Self.welcome, gen: stream.gen, fresh: true, collectSnapshot: true)
        host.streamSnapshot("text of \(block)")
        await wait("a screen") { host.hasScreen }
        return host
    }

    private func isCurrent(_ host: TerminalHost) async {
        host.stream.fence.arrived()
        await wait("the fence down") { host.hasLiveScreen }
    }

    private func pause() async { try? await Task.sleep(for: .milliseconds(300)) }

    /// A screen behind the fence may be old: only the current one counts, and it is said once it is drawn.
    func testALivePaneIsToldOnce() async throws {
        let r = try rig(), host = try await pane(r)
        var told = 0
        r.w.launchLive.whenLive { told += 1 }
        r.w.launchLive.look()
        await pause()
        XCTAssertEqual(told, 0, "not current yet")
        let drawn = host.term.renderer.framesDrawn
        await isCurrent(host)
        await wait("the word") { told == 1 }
        XCTAssertGreaterThan(host.term.renderer.framesDrawn, drawn)
        r.w.launchLive.look()
        await pause()
        XCTAssertEqual(told, 1)
    }

    /// The pane was faster than the splash.
    func testOneThatCameBeforeAnybodyAskedIsKept() async throws {
        let r = try rig(), host = try await pane(r)
        await isCurrent(host)
        await wait("the frame") { !r.w.launchLive.isWaiting }
        var told = 0
        r.w.launchLive.whenLive { told += 1 }
        XCTAssertEqual(told, 1)
    }

    func testThePaneOfATabThatWasLeftSaysNothing() async throws {
        let r = try rig(), host = try await pane(r)
        var told = 0
        r.w.launchLive.whenLive { told += 1 }
        r.w.selection = r.sel("w2")
        await isCurrent(host)
        r.w.selection = r.sel("w1")
        r.w.launchLive.look()
        await pause()
        XCTAssertEqual(told, 0)
    }

    /// Chosen between the pane's being current and its frame.
    func testAnotherTabInTheFramesPlaceSaysNothing() async throws {
        let r = try rig(), host = try await pane(r)
        var told = 0
        r.w.launchLive.whenLive { told += 1 }
        await isCurrent(host)
        r.w.launchLive.look()
        r.w.selection = r.sel("w2")
        await pause()
        XCTAssertEqual(told, 0)
    }

    func testUnderTheSavedTextItWaitsForThatToGo() async throws {
        let r = try rig()
        r.w.saved = .init(tab: SavedTab(selection: r.sel("w1"), address: r.server.config.url, active: "bw1", title: "zsh", canvas: .zero,
                                        reach: 0, look: .init(font: "", size: 12), date: Date(),
                                        panes: [.init(block: "bw1", rect: nil, text: "old", cols: 40, rows: 10)]))
        let host = try await pane(r)
        var told: [Bool] = []
        r.w.launchLive.whenLive { told.append(r.w.saved == nil) }
        await isCurrent(host)
        await wait("the word") { !told.isEmpty }
        XCTAssertEqual(told, [true])
    }

    func testUnderTheAppsCoverItSaysNothing() async throws {
        let lock = AppLock(on: true, parts: .init(check: { _ in .refused }, cancel: {}, method: { .faceID }))
        let r = try rig(lock: lock), host = try await pane(r)
        XCTAssertTrue(lock.hides)
        var told = 0
        r.w.launchLive.whenLive { told += 1 }
        await isCurrent(host)
        await pause()
        XCTAssertEqual(told, 0)
        XCTAssertFalse(r.w.launchLive.isWaiting)
    }

    func testNothingIsSaidOnceTheSplashHasGone() async throws {
        let r = try rig(), host = try await pane(r)
        var told = 0
        r.w.launchLive.whenLive { told += 1 }
        r.w.launchLive.end()
        await isCurrent(host)
        await pause()
        XCTAssertEqual(told, 0)
    }
}
