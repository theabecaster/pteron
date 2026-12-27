import RexKit
import SwiftUI
import XCTest
@testable import Pteron

/// The palette's part of the front pane rule, through SwiftUI: `PaneHostView` tells its host
/// that the palette lies over it when the app's model opens one, and that it is gone when the
/// model closes it.
@MainActor
final class PaneFrontWiringTests: XCTestCase {
    private var window: UIWindow!
    private var prefs: Prefs!
    private var panesBefore = 0

    override func setUp() async throws {
        panesBefore = GhosttyRenderThread.shared.paneCount
        let suite = "pane-front-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        prefs = Prefs(defaults: defaults)
        // The keyboard stays down: nothing here needs it.
        UserDefaults.standard.set("none", forKey: "focus")
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 382, height: 700))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "focus")
        window.isHidden = true
        window.rootViewController = nil
        window = nil
        prefs = nil
        var turns = 0
        let giveUp = ContinuousClock.now + .seconds(10)
        while GhosttyRenderThread.shared.paneCount > panesBefore, turns < 1500, ContinuousClock.now < giveUp {
            turns += 1
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func wait(_ what: String, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let giveUp = ContinuousClock.now + .seconds(10)
        for _ in 0..<1500 where ContinuousClock.now < giveUp {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("timed out waiting for \(what)", file: file, line: line)
    }

    /// A block another creator made gets no host, so no stream and no claim. A terminal, and a
    /// block whose server names no creator, get one as always.
    func testOnlyABlockThatMayBeATerminalGetsAHost() async throws {
        let model = AppModel(prefs: prefs, connect: false)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers.append(server)
        let creators = ["old": nil, "shell": "com.superlogical.terminal", "welcome": "com.superlogical.onboarding"]
        let blocks = creators.map { id, creator -> JSONObject in
            var o: JSONObject = ["block_id": id]
            if let creator { o["creator_name"] = creator }
            return o
        }
        server.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "active_window_id": "w1", "windows": [
            ["window_id": "w1", "layers": [["kind": "tiled", "blocks": blocks] as JSONObject]] as JSONObject]])]
        let pool = TerminalHostPool()
        func host(_ block: String) -> TerminalHost? {
            pool.host(for: TerminalHostPool.Key(server: server.id, session: "s1", block: block))
        }
        let panes = VStack {
            ForEach(["welcome", "old", "shell"], id: \.self) {
                PaneView(server: server, sessionID: "s1", blockID: $0, active: false, onFocus: {})
            }
        }
        window.rootViewController = UIHostingController(rootView: panes.environment(model).environment(model.front).environment(prefs).environment(pool))
        window.makeKeyAndVisible()
        await wait("the terminals to get their hosts") { host("old")?.window != nil && host("shell")?.window != nil }
        XCTAssertNil(host("welcome"))
        window.rootViewController = nil
        host("old")?.evict()
        host("shell")?.evict()
    }

    func testThePaletteOpeningAndClosingReachesThePane() async {
        let model = AppModel(prefs: prefs, connect: false)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers.append(server)
        let pool = TerminalHostPool()
        let host = TerminalHost(stream: TerminalStream(control: server.control, sessionID: "work", blockID: "b0"),
                                sizing: .mirror, fontSize: CGFloat(prefs.fontSize), theme: ThemeStore.fallback)
        pool.add(host, for: TerminalHostPool.Key(server: server.id, session: "work", block: "b0"))
        let pane = PaneView(server: server, sessionID: "work", blockID: "b0", active: true, onFocus: {})
        window.rootViewController = UIHostingController(rootView: pane.environment(model).environment(model.front).environment(prefs).environment(pool))
        window.makeKeyAndVisible()
        await wait("the pane to take its host") { host.window != nil && host.isActive }
        host.appActiveChanged(true)
        XCTAssertFalse(host.underPalette)
        XCTAssertTrue(host.isFrontPane)

        // The palette opens (`GoToCenter.open` sets the model's palette).
        model.front.goTo = GoToModel(scope: .anything, target: nil, center: nil, anchor: nil)
        await wait("the pane to hear of the palette") { host.underPalette }
        XCTAssertFalse(host.isFrontPane, "under the palette no pane is the front pane")
        XCTAssertFalse(host.term.programFocus.front)

        model.front.goTo = nil
        await wait("the pane to hear that the palette is gone") { !host.underPalette }
        XCTAssertTrue(host.isFrontPane)
        XCTAssertTrue(host.term.programFocus.front)

        window.rootViewController = nil
        host.evict()
    }

    /// A pane under a cover SwiftUI presents, as the root's are.
    private struct CoveredPane: View {
        @Environment(AppModel.self) private var model
        let server: ServerConnection

        var body: some View {
            PaneView(server: server, sessionID: "work", blockID: "b0", active: false, onFocus: {})
                .fullScreenCover(isPresented: Binding(get: { model.front.showPairing }, set: { model.front.showPairing = $0 })) { Color.blue }
        }
    }

    /// Whatever is presented over a pane, by SwiftUI or by UIKit, over all of it or part, the
    /// screen's owner hears that the pane is out of view, and that it is back (`ScreenAwake`).
    func testAnythingPresentedTakesThePaneOutOfView() async throws {
        let model = AppModel(prefs: prefs, connect: false)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers.append(server)
        let pool = TerminalHostPool(), panes = WindowPanes()
        let pane = CoveredPane(server: server)
        let root = UIHostingController(rootView: pane.environment(model).environment(model.front).environment(prefs).environment(pool).environment(panes))
        window.rootViewController = root
        window.makeKeyAndVisible()
        func seen() -> Bool { model.awake.inView == [.init(server: server.id, block: "b0")] }
        func hidden() -> Bool { model.awake.inView.isEmpty }
        await wait("the pane to come into view, active or not") { seen() }

        model.front.showPairing = true
        await wait("SwiftUI to present the cover") { root.presentedViewController != nil }
        await wait("a SwiftUI cover to hide it") { hidden() }
        model.front.showPairing = false
        await wait("the pane to be back after the cover") { seen() }

        for style in [UIModalPresentationStyle.pageSheet, .fullScreen] {
            await wait("the last cover to be gone") { root.presentedViewController == nil }
            let over = UIViewController()
            over.modalPresentationStyle = style
            root.present(over, animated: false)
            await wait("UIKit style \(style.rawValue) to hide it") { hidden() }
            over.dismiss(animated: false)
            await wait("the pane to be back after style \(style.rawValue)") { seen() }
        }

        model.front.goTo = GoToModel(scope: .anything, target: nil, center: nil, anchor: nil)
        await wait("the palette to hide it") { hidden() }
        model.front.goTo = nil
        await wait("the pane to be back after the palette") { seen() }
        panes.setCovered(true)
        XCTAssertTrue(model.awake.inViewNow.isEmpty, "the board")
        await wait("the board to hide it") { hidden() }
        panes.setCovered(false)
        await wait("the pane to be back after the board") { seen() }

        // The tab was left.
        window.rootViewController = nil
        await wait("the pane to leave the screen") { hidden() }
        pool.host(for: TerminalHostPool.Key(server: server.id, session: "work", block: "b0"))?.evict()
    }

    /// A pane let go while it is out of its window, before it has stayed away, still leaves: its
    /// host is gone and nobody could say so later.
    func testAPaneLetGoOutOfItsWindowHasLeft() async throws {
        let model = AppModel(prefs: prefs, connect: false)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers.append(server)
        let pool = TerminalHostPool()
        let pane = PaneView(server: server, sessionID: "work", blockID: "b0", active: true, onFocus: {})
        window.rootViewController = UIHostingController(rootView: pane.environment(model).environment(model.front).environment(prefs).environment(pool))
        window.makeKeyAndVisible()
        await wait("the pane to come into view") { !model.awake.inView.isEmpty }
        let host = try XCTUnwrap(pool.host(for: TerminalHostPool.Key(server: server.id, session: "work", block: "b0")))
        host.removeFromSuperview()
        XCTAssertFalse(model.awake.inViewNow.isEmpty, "a fold does this too")
        host.evict()
        XCTAssertTrue(model.awake.inViewNow.isEmpty)
        await wait("the views to hear of it") { model.awake.inView.isEmpty }
        window.rootViewController = nil
    }
}
