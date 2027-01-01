import RexKit
import SwiftUI
import XCTest
@testable import Pteron

/// Two windows of the app over one set of computers and one pool of terminals. The windows are
/// joined by hand: the test host's device may show one only.
@MainActor
final class SeveralWindowsTests: XCTestCase {
    private var screens: [UIWindow] = []
    private var panesBefore = 0

    override func setUp() async throws {
        panesBefore = GhosttyRenderThread.shared.paneCount
        UserDefaults.standard.set("none", forKey: "focus")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "focus")
        for w in screens { remove(w) }
        screens = []
        Notice.shared.place = nil
        Notice.shared.dismiss()
        await eventually { GhosttyRenderThread.shared.paneCount <= self.panesBefore }
        XCTAssertLessThanOrEqual(GhosttyRenderThread.shared.paneCount, panesBefore, "panes left behind")
    }

    // MARK: Set-up

    /// A computer with one session of four tabs of one pane each, w1 on screen.
    private func app(lock: AppLock? = nil) throws -> (AppModel, ServerConnection) {
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "SeveralWindowsTests-\(UUID().uuidString)")))
        let app = AppModel(prefs: prefs, connect: false, lock: lock)
        let s = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                 prefs: prefs, notifier: app.notifier, deviceID: "a1b2c3d4")
        app.servers.append(s)
        s.sessions = [SessionEntry(id: "work", label: "work")]
        s.views["work"] = tabs(["w1", "w2", "w3", "w4"])
        s.phase = .online
        s.synced = true
        s.agentsWereRead()
        app.front.select(s, session: "work", window: "w1")
        return (app, s)
    }

    private func tabs(_ ids: [String], revision: Int = 1) -> SessionView {
        CloseNextTests.view("work", ids, revision: revision)
    }

    private func second(_ app: AppModel, _ id: String = "scene-2", active: Bool = false) -> WindowModel {
        let w = WindowModel(app: app, later: true)
        w.activeAppearance = active
        w.rooted = true
        w.sceneID = id
        app.windowList.join(w)
        return w
    }

    @discardableResult
    private func show(_ app: AppModel, _ w: WindowModel) -> UIWindow {
        let screen = Hosted.window(RootView().agentToasts().environment(app).environment(w).environment(app.prefs)
            .environment(\.scenePhase, .active))
        screens.append(screen)
        return screen
    }

    private func remove(_ w: UIWindow) {
        w.isHidden = true
        w.rootViewController = nil
        w.windowScene = nil
    }

    private func host(_ app: AppModel, _ s: ServerConnection, _ tab: String) -> TerminalHost? {
        app.pool.host(for: .init(server: s.id, session: "work", block: "b" + tab))
    }

    private func finish(_ app: AppModel) async {
        for w in screens { remove(w) }
        screens = []
        await eventually { app.windows.allSatisfy { $0.panes == nil } }
        for s in app.servers { for t in ["w1", "w2", "w3", "w4"] { host(app, s, t)?.evict() } }
    }

    // MARK: One window

    /// Nothing of the rules between windows runs, whatever happens to the one there is.
    func testOneWindowIsAsBefore() throws {
        let (app, s) = try app()
        let one = app.front, list = app.windowList
        XCTAssertTrue(app.windows.count == 1 && !list.several && !one.later && one.joined)
        list.set(one, onScreen: false)
        XCTAssertTrue(one.onScreen, "the app's own background is not this")
        list.appearance(false, of: one)
        list.used(one)
        XCTAssertEqual(one.lastUse, 0)
        XCTAssertEqual(one.took, 0)
        XCTAssertTrue(app.front === one && list.watcher === one && one.holdsTab)
        XCTAssertTrue(list.elsewhere(from: one).isEmpty)
        XCTAssertTrue(list.window(for: TabKey(server: s.id, window: "w9")) === one)
        Notice.shared.show("Tab closed.")
        XCTAssertNil(Notice.shared.window)
        list.sceneGone(one)
        XCTAssertTrue(app.front === one, "the last window stays, for the next root")
        XCTAssertTrue(list.take() === one)
        XCTAssertTrue(app.prefs.windowTabs.isEmpty)
    }

    /// Where the device shows one window, every root shows that one.
    func testADeviceOfOneWindowNeverMakesAnother() throws {
        let (app, _) = try app()
        app.windowList.allowed = { false }
        let one = app.windowList.take()
        XCTAssertTrue(app.windowList.take() === one && app.windows.count == 1)
        app.windowList.allowed = { true }
        XCTAssertFalse(app.windowList.take() === one)
    }

    // MARK: A load on a slow link, of a pane that is off screen

    /// The pane of w1, loading on a link measured slow in the window of `one`.
    private func loading(_ app: AppModel, _ s: ServerConnection, in one: WindowModel) async throws -> (TerminalHost, UIWindow) {
        s.control.measureForTesting(0.3)
        app.pool.power = { (lowPower: false, hot: false) }
        let screen = show(app, one)
        await eventually { self.host(app, s, "w1")?.window === screen }
        let pane = try XCTUnwrap(host(app, s, "w1"))
        XCTAssertTrue(pane.stream.loadsHistory)
        return (pane, screen)
    }

    /// The pane of w2 is in `screen` and dials for its first screen.
    private func opens(_ app: AppModel, _ s: ServerConnection, in screen: UIWindow) async throws -> TerminalHost {
        await eventually { self.host(app, s, "w2")?.window === screen }
        let pane = try XCTUnwrap(host(app, s, "w2"))
        XCTAssertTrue(pane.window === screen)
        pane.stream.onOpening?()
        return pane
    }

    /// Whichever window draws first: the old one with its next tab, or the new one with the tab that moves.
    func testATabThatMovesToAnotherWindowGoesOnLoading() async throws {
        for oldFirst in [true, false] {
            let (app, s) = try app()
            let one = app.front, tab = try XCTUnwrap(one.selection)
            let (moves, a) = try await loading(app, s, in: one)
            moves.leaveTiming.settle = 30
            let two = second(app)
            let early = oldFirst ? nil : show(app, two)
            two.select(s, session: "work", window: "w1")
            if let early { await eventually { moves.window === early } }
            one.movedOut(tab)
            XCTAssertEqual(one.selection?.windowID, "w2")
            _ = try await opens(app, s, in: a)
            XCTAssertEqual(moves.window == nil, oldFirst)
            XCTAssertFalse(moves.isParked, "old window first: \(oldFirst)")
            let b = early ?? show(app, two)
            await eventually { moves.window === b }
            XCTAssertTrue(moves.window === b && moves.stream.loadsHistory)
            moves.leaveTiming.settle = 0.5
            await finish(app)
        }
    }

    /// Under a full-screen sheet or the agent board a tab was not left, until its window goes to another one.
    func testACoveredTabGoesOnLoading() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        let (covered, a) = try await loading(app, s, in: one)
        one.panes?.setCovered(true)
        two.select(s, session: "work", window: "w2")
        let opened = try await opens(app, s, in: show(app, two))
        XCTAssertFalse(covered.isParked, "the board")
        one.panes?.setCovered(false)
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .fullScreen
        a.rootViewController?.present(sheet, animated: false)
        await eventually { covered.window == nil }
        XCTAssertNil(covered.window)
        await eventually { covered.isWarm || covered.isParked }
        opened.stream.onOpening?()
        XCTAssertTrue(covered.isWarm && covered.stream.loadsHistory, "the sheet")
        one.select(s, session: "work", window: "w3")
        opened.stream.onOpening?()
        XCTAssertNil(host(app, s, "w1"), "left, with no screen to keep")
        await withCheckedContinuation { done in a.rootViewController?.dismiss(animated: false) { done.resume() } }
        // Not `finish`: a root that presented is still held a minute later.
        for t in ["w2", "w3"] { host(app, s, t)?.evict() }
    }

    // MARK: The window in use

    func testCommandsGoToTheWindowInUse() throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        XCTAssertTrue(app.front === two, "a window that comes is the one in use")
        AppShortcutCommands.run(.newTab, app)
        XCTAssertTrue(two.lastCommand?.command == .newTab && one.lastCommand == nil)
        one.used()
        XCTAssertTrue(app.front === one)
        AppShortcutCommands.run(.closeTab, app)
        XCTAssertTrue(one.lastCommand?.command == .closeTab && two.lastCommand?.command == .newTab)
        two.select(s, session: "work", window: "w2")
        XCTAssertTrue(app.front === two, "a tab picked there")
        XCTAssertEqual(app.prefs.lastSelection?.windowID, "w2")
        one.used()
        XCTAssertEqual(app.prefs.lastSelection?.windowID, "w1", "a launch opens the tab of the window used last")
    }

    /// Side by side the system draws both as active. The one that was asked for comes first, until the
    /// person uses the other.
    func testTheWindowThatAskedForAnotherComesBackIntoUse() throws {
        let (app, _) = try app()
        let one = app.front
        _ = ask(app)
        one.offersNewWindow = true
        one.activeAppearance = true
        one.openNewWindow()
        let two = self.asked(app, active: true)
        XCTAssertTrue(app.front === two)
        XCTAssertTrue(one.activeAppearance && two.activeAppearance, "as the system says")
        one.used()
        XCTAssertTrue(app.front === one)
        two.used()
        XCTAssertTrue(app.front === two)
        // Drawn as the only active one: that decides, as ever.
        app.windowList.appearance(false, of: two)
        XCTAssertTrue(app.front === one)
    }

    /// Only the window in use has a front pane, and only that one takes the keyboard by itself.
    func testOnlyTheWindowInUseHasAFrontPane() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        two.select(s, session: "work", window: "w2")
        let a = show(app, one), b = show(app, two)
        await eventually { self.host(app, s, "w1")?.window === a && self.host(app, s, "w2")?.window === b }
        let first = try XCTUnwrap(host(app, s, "w1")), other = try XCTUnwrap(host(app, s, "w2"))
        for h in [first, other] { h.appActiveChanged(true) }
        await eventually { other.isFrontPane }
        XCTAssertTrue(other.isFrontPane && !first.isFrontPane)
        XCTAssertTrue(first.inView, "beside it, still seen")
        XCTAssertTrue(first.otherWindowInUse && !other.otherWindowInUse)
        // A key typed there, on the software keyboard, which is no touch in the window.
        first.used()
        XCTAssertTrue(app.front === one)
        XCTAssertTrue(first.isFrontPane && !other.isFrontPane)
        // What a pane runs, its own window runs.
        other.onCommand?(.splitRight)
        XCTAssertTrue(two.lastCommand?.command == .splitRight && one.lastCommand == nil)
        await finish(app)
    }

    func testAPaneTakesNoKeyboardFromTheWindowInUse() {
        for holder in [KeyboardFocusPolicy.Holder.nobody, .terminal, .composeField, .findField] {
            var s = KeyboardFocusPolicy.Situation(hardwareKeyboard: true, hadKeyboard: true, holder: holder)
            XCTAssertTrue(KeyboardFocusPolicy.takesKeyboard(s))
            s.otherWindowInUse = true
            XCTAssertFalse(KeyboardFocusPolicy.takesKeyboard(s))
        }
    }

    /// The pane of the window that comes into use takes the keyboard from the other's.
    func testTheKeyboardFollowsTheWindowInUse() async throws {
        UserDefaults.standard.removeObject(forKey: "focus")
        try XCTSkipUnless(UIApplication.shared.applicationState == .active, "the test host is not in the foreground")
        panesBefore += 1  // UIKit may keep the last view that had the keyboard.
        let (app, s) = try app()
        let one = app.front, two = second(app)
        two.select(s, session: "work", window: "w2")
        let a = show(app, one), b = show(app, two)
        await eventually { self.host(app, s, "w1")?.window === a && self.host(app, s, "w2")?.window === b }
        let first = try XCTUnwrap(host(app, s, "w1")), other = try XCTUnwrap(host(app, s, "w2"))
        for h in [first, other] { h.hardwareKeyboard = { true } }
        one.used()
        await eventually { first.term.isFirstResponder }
        try XCTSkipUnless(first.term.isFirstResponder, "the test host gave no first responder")
        // A pane that appears in the other window leaves it there.
        two.select(s, session: "work", window: "w3", byUser: false)
        await eventually { self.host(app, s, "w3")?.window === b }
        host(app, s, "w3")?.hardwareKeyboard = { true }
        NotificationCenter.default.post(name: UITextField.textDidEndEditingNotification, object: nil)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(first.term.isFirstResponder)
        XCTAssertNotEqual(host(app, s, "w3")?.term.isFirstResponder, true)
        two.used()
        await eventually { self.host(app, s, "w3")?.term.isFirstResponder == true }
        XCTAssertEqual(host(app, s, "w3")?.term.isFirstResponder, true)
        XCTAssertTrue(first.term.isFirstResponder, "each window has a first responder of its own")
        await finish(app)
    }

    private final class Claims: FitClaimTransport {
        var resizes: [(cols: Int, rows: Int)] = []
        func own() async -> FitClaimAnswer { .done }
        func resize(cols: Int, rows: Int) async -> FitClaimAnswer {
            resizes.append((cols, rows))
            return .done
        }
        func disown() async {}
        func whenConnected(_ body: @escaping @MainActor () -> Void) {}
    }

    /// Notes what a pane's terminal types, and hands it on to the pane.
    private final class Typed: TerminalEngineDelegate {
        weak var host: TerminalHost?
        var bytes: [UInt8] = []
        init(_ host: TerminalHost) { self.host = host }
        func engineGridChanged(cols: Int, rows: Int) { host?.engineGridChanged(cols: cols, rows: rows) }
        func engineSend(_ sent: [UInt8]) {
            bytes += sent
            host?.engineSend(sent)
        }
    }

    /// Switching windows resizes nothing and takes no keyboard away.
    private func switchWindows(hardware: Bool) async throws {
        UserDefaults.standard.removeObject(forKey: "focus")
        try XCTSkipUnless(UIApplication.shared.applicationState == .active, "the test host is not in the foreground")
        panesBefore += 2  // UIKit may keep the last view that had the keyboard, of each window.
        let (app, s) = try app()
        let one = app.front, two = second(app)
        two.select(s, session: "work", window: "w2")
        var panes: [(host: TerminalHost, claims: Claims)] = []
        for tab in ["w1", "w2"] {
            let claims = Claims()
            let host = TerminalHost(stream: TerminalStream(control: s.control, sessionID: "work", blockID: "b" + tab), sizing: .fit,
                                    fontSize: CGFloat(app.prefs.fontSize), theme: ThemeStore.fallback, claim: FitClaim(transport: claims))
            host.hardwareKeyboard = { hardware }
            app.pool.add(host, for: .init(server: s.id, session: "work", block: "b" + tab))
            panes.append((host, claims))
        }
        let a = show(app, one), b = show(app, two)
        let first = panes[0].host, other = panes[1].host
        await wait("the panes") { first.window === a && other.window === b }
        for (w, host) in [(one, first), (two, other)] {
            w.used()
            host.retakeKeyboard(.shown)
            await eventually { host.term.isFirstResponder }
        }
        try XCTSkipUnless(first.term.isFirstResponder && other.term.isFirstResponder, "the test host gave no first responder")
        // The bars and the keyboard have taken their room, and the computer has answered.
        await wait("the first sizes") { panes.allSatisfy { !$0.claims.resizes.isEmpty } }
        var before = -1
        while before != panes.reduce(0, { $0 + $1.claims.resizes.count }) {
            before = panes.reduce(0) { $0 + $1.claims.resizes.count }
            for p in panes { if let r = p.claims.resizes.last { p.host.streamResized(cols: r.cols, rows: r.rows, owner: nil) } }
            try await Task.sleep(for: .milliseconds(800))
        }
        let counts = panes.map(\.claims.resizes.count), grids = panes.map { [$0.host.term.cols, $0.host.term.rows] }
        for w in [one, two, one, two] {
            w.used()
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(app.front === w)
            XCTAssertTrue(first.term.isFirstResponder && other.term.isFirstResponder, "no keyboard goes")
            XCTAssertEqual(panes.map(\.claims.resizes.count), counts, "nothing is resized on the computer")
            XCTAssertEqual(panes.map { [$0.host.term.cols, $0.host.term.rows] }, grids)
        }
        await finish(app)
    }

    func testSwitchingWindowsResizesNothingWithAHardwareKeyboard() async throws { try await switchWindows(hardware: true) }

    func testSwitchingWindowsResizesNothingWithTheOnScreenKeyboard() async throws { try await switchWindows(hardware: false) }

    /// Each window keeps its bar: a key on the one of the window that isn't in use goes to that window's
    /// pane, and brings the window into use.
    func testAKeyOnTheBarGoesToItsOwnWindow() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        two.select(s, session: "work", window: "w2")
        let a = show(app, one), b = show(app, two)
        await eventually { self.host(app, s, "w1")?.window === a && self.host(app, s, "w2")?.window === b }
        let first = try XCTUnwrap(host(app, s, "w1")), other = try XCTUnwrap(host(app, s, "w2"))
        let mine = Typed(first), its = Typed(other)
        first.term.engineDelegate = mine
        other.term.engineDelegate = its
        for hardware in [true, false] {
            for h in [first, other] { h.hardwareKeyboard = { hardware } }
            mine.bytes = []
            two.used()
            first.keyBar.fire("esc")
            XCTAssertTrue(mine.bytes == [0x1b] && its.bytes.isEmpty)
            XCTAssertTrue(app.front === one)
            // A modifier sends nothing, and counts all the same.
            other.keyBar.fire("ctrl")
            XCTAssertTrue(app.front === two)
            XCTAssertTrue(mine.bytes == [0x1b] && its.bytes.isEmpty)
        }
        first.term.engineDelegate = first
        other.term.engineDelegate = other
        await finish(app)
    }

    /// A key held down in one window stops repeating when the other comes into use.
    func testAHeldKeyStopsWhenTheOtherWindowComesIntoUse() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        two.select(s, session: "work", window: "w2")
        let a = show(app, one)
        await eventually { self.host(app, s, "w1")?.window === a }
        let pane = try XCTUnwrap(host(app, s, "w1"))
        one.used()
        pane.keyRepeat.start(usage: 4, timing: .command, while: { true }) {}
        XCTAssertTrue(pane.keyRepeat.isRepeating)
        two.used()
        XCTAssertFalse(pane.keyRepeat.isRepeating)
        await finish(app)
    }

    // MARK: One tab, one window

    /// The pane has one host, one stream and one size, whichever windows have its tab selected.
    func testATabShowsInOneWindow() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        let a = show(app, one)
        await eventually { self.host(app, s, "w1")?.window === a }
        let pane = try XCTUnwrap(host(app, s, "w1"))
        let b = show(app, two)
        two.select(s, session: "work", window: "w1")
        XCTAssertTrue(two.holdsTab && !one.holdsTab)
        XCTAssertTrue(one.current == nil && one.selected != nil)
        await eventually { pane.window === b }
        XCTAssertTrue(pane.window === b && host(app, s, "w1") === pane, "the same terminal")
        XCTAssertTrue(pane.windowPanes === two.panes)

        // The other goes on to another tab: the first has it again.
        two.select(s, session: "work", window: "w2")
        XCTAssertTrue(one.holdsTab && one.current != nil)
        await eventually { pane.window === a }
        XCTAssertTrue(pane.window === a && host(app, s, "w1") === pane)
        await finish(app)
    }

    func testAReturningWindowTakesNoTabBack() throws {
        let (app, s) = try app()
        let one = app.front, two = second(app), list = app.windowList
        two.select(s, session: "work", window: "w1")
        one.select(s, session: "work", window: "w1")
        XCTAssertTrue(one.holdsTab && !two.holdsTab)
        list.set(one, onScreen: false)
        XCTAssertTrue(two.holdsTab && !one.holdsTab)
        list.set(one, onScreen: true)
        XCTAssertTrue(two.holdsTab && !one.holdsTab, "it is being read there")
        list.sceneGone(two)
        XCTAssertTrue(one.holdsTab && app.windows.count == 1)
    }

    /// A tab that closes sends each window to a tab of its own.
    func testAClosedTabLeavesEachWindowATabOfItsOwn() throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        one.select(s, session: "work", window: "w2")
        one.select(s, session: "work", window: "w1")
        two.select(s, session: "work", window: "w1")
        s.views["work"] = tabs(["w2", "w3", "w4"], revision: 2)
        let shown = [one, two].compactMap { $0.selection?.windowID }
        XCTAssertEqual(Set(shown).count, 2, "\(shown)")
        XCTAssertTrue(one.holdsTab && two.holdsTab)

        // The tab of one of them: the other keeps its own, and is not where the first goes.
        let kept = two.selection, gone = one.selection?.windowID
        let left: [String] = ["w2", "w3", "w4"].filter { $0 != gone }
        s.views["work"] = tabs(left, revision: 3)
        XCTAssertEqual(two.selection, kept)
        XCTAssertTrue(one.selection?.windowID != kept?.windowID && one.selection != nil)
        // And with nothing else left, none.
        s.views["work"] = tabs([kept!.windowID], revision: 4)
        XCTAssertNil(one.current)
        XCTAssertEqual(two.selection, kept)
    }

    // MARK: Off the screen

    /// For its panes a window that leaves the screen is the app leaving it; the other's go on.
    func testAWindowOffTheScreenDrawsAndClaimsNothing() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app), list = app.windowList
        two.select(s, session: "work", window: "w2")
        let a = show(app, one), b = show(app, two)
        await eventually { self.host(app, s, "w1")?.window === a && self.host(app, s, "w2")?.window === b }
        let first = try XCTUnwrap(host(app, s, "w1")), other = try XCTUnwrap(host(app, s, "w2"))
        for h in [first, other] { h.appActiveChanged(true) }
        one.used()
        XCTAssertTrue(first.term.isDrawing && other.term.isDrawing)
        list.set(one, onScreen: false)
        XCTAssertTrue(app.front === two, "keys go to the one that is left")
        XCTAssertTrue(first.windowAway && !first.term.isDrawing && !first.isFrontPane && !first.inView)
        XCTAssertTrue(first.isAway, "no layout claims a size")
        XCTAssertTrue(!other.windowAway && other.term.isDrawing && !other.isAway)
        // The app leaves and comes back with the other window only.
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification,
                     UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.post(name: name, object: UIApplication.shared)
        }
        XCTAssertTrue(!first.term.isDrawing && first.isAway && !first.isFrontPane)
        XCTAssertTrue(other.term.isDrawing && !other.isAway)
        // Its tab asked for by the app itself wakes nothing and changes no order.
        app.reconnect.select(nil)
        one.select(s, session: "work", window: "w3", byUser: false)
        XCTAssertTrue(app.front === two)
        XCTAssertTrue(VisiblePanes.onScreen(in: app) == ["bw2"])
        list.set(one, onScreen: true)
        await eventually { self.host(app, s, "w3")?.term.isDrawing == true }
        XCTAssertEqual(host(app, s, "w3")?.term.isDrawing, true)
        XCTAssertEqual(host(app, s, "w3")?.isAway, false)
        await finish(app)
    }

    // MARK: App-wide

    func testTheWatchersRunInOneWindow() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app), list = app.windowList
        two.select(s, session: "work", window: "w2")
        let before = RenderCount.value(.appWatchers)
        let a = show(app, one)
        await eventually { self.host(app, s, "w1")?.window === a }
        let with = RenderCount.value(.appWatchers)
        XCTAssertGreaterThan(with, before)
        let b = show(app, two)
        await eventually { self.host(app, s, "w2")?.window === b }
        XCTAssertEqual(RenderCount.value(.appWatchers), with, "not in the second")
        list.set(one, onScreen: false)
        XCTAssertTrue(list.watcher === two)
        await eventually { RenderCount.value(.appWatchers) > with }
        XCTAssertGreaterThan(RenderCount.value(.appWatchers), with, "in the one that is left")
        await finish(app)
    }

    /// A computer is left only when no window has it: its kept panes stay until then.
    func testAPaneIsKeptWhileAnyWindowHasItsComputer() {
        let a = UUID(), b = UUID()
        XCTAssertFalse(ParkPolicy.isStale(server: a, session: "s", selected: [a, b], servers: [a, b], sessions: [:]))
        XCTAssertTrue(ParkPolicy.isStale(server: a, session: "s", selected: [b], servers: [a, b], sessions: [:]))
    }

    func testANoticeShowsInTheWindowInUseAndNoOther() throws {
        let (app, _) = try app()
        let one = app.front, n = Notice.shared
        n.show("Copied")
        let two = second(app)
        XCTAssertTrue(n.draws(in: nil, of: two) && !n.draws(in: nil, of: one), "one that was up goes on in one of them")
        n.show("Tab closed.")
        one.used()
        XCTAssertTrue(n.draws(in: nil, of: two) && !n.draws(in: nil, of: one), "it stays where it came up")
        n.show("Tab closed.")
        XCTAssertTrue(n.draws(in: nil, of: one) && !n.draws(in: nil, of: two))
        app.windowList.set(one, onScreen: false)
        XCTAssertTrue(n.draws(in: nil, of: two), "its window left the screen")
        n.show("Deploy asks: Branch", in: two)
        app.windowList.sceneGone(two)
        XCTAssertTrue(n.window == nil && n.draws(in: nil, of: one))
    }

    /// Only the window in use takes what programs said, and shows it.
    func testAToastComesUpInTheWindowInUse() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        two.select(s, session: "work", window: "w2")
        let a = show(app, one), b = show(app, two)
        await eventually { one.panes != nil && two.panes != nil }
        XCTAssertTrue(Hosted.setAccessibility(on: true))
        defer { _ = Hosted.setAccessibility(on: false) }
        one.used()
        app.notifier.post(AgentAlert(serverID: s.id, sessionID: "work", windowID: "w4", blockID: "bw4", title: "Claude has a question",
                                      body: "", date: Date()))
        func says(_ w: UIWindow) -> Bool {
            Hosted.accessibilityElements(in: w).contains { $0.accessibilityLabel?.contains("Claude has a question") == true }
        }
        await eventually { says(a) }
        XCTAssertTrue(says(a) && !says(b))
        await finish(app)
    }

    /// An alert that waited for a sheet to go, when the other window is the one in use by then.
    func testAToastThatWaitedComesUpInNoWindowThatIsNotInUse() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        two.select(s, session: "work", window: "w2")
        let a = show(app, one), b = show(app, two)
        await eventually { one.panes != nil && two.panes != nil }
        XCTAssertTrue(Hosted.setAccessibility(on: true))
        defer { _ = Hosted.setAccessibility(on: false) }
        one.used()
        let sheet = UIViewController()
        a.rootViewController?.present(sheet, animated: false)
        await eventually { ScreenInspector.modalPresented(over: a) }
        s.meta["bw4"] = BlockMeta()
        s.meta["bw4"]?.statuses = ["claude": ProgramStatus(["id": "claude", "app": "claude", "state": "blocked"])]
        app.notifier.post(AgentAlert(serverID: s.id, sessionID: "work", windowID: "w4", blockID: "bw4", title: "Claude has a question",
                                      body: "", date: Date()))
        func says(_ w: UIWindow) -> Bool {
            Hosted.accessibilityElements(in: w).contains { $0.accessibilityLabel?.contains("Claude has a question") == true }
        }
        try await Task.sleep(for: .milliseconds(200))
        two.used()
        sheet.dismiss(animated: false)
        try await Task.sleep(for: .milliseconds(2500))
        XCTAssertFalse(says(a) || says(b))
        one.used()
        await wait("the alert") { says(a) }
        await finish(app)
    }

    // MARK: From outside

    func testATabAskedForOpensWhereItIsElseWhereTheSystemSaysElseInTheOneInUse() throws {
        let (app, s) = try app()
        let one = app.front, two = second(app), list = app.windowList
        two.select(s, session: "work", window: "w2")
        let w1 = TabKey(server: s.id, window: "w1"), w3 = TabKey(server: s.id, window: "w3")
        XCTAssertTrue(list.window(for: w1) === one, "it shows there")
        XCTAssertTrue(list.window(for: w3) === two, "in use")
        XCTAssertTrue(list.window(for: w3, asked: one) === one, "the system's choice")
        XCTAssertTrue(list.window(for: w1, asked: two) === one)
        list.set(one, onScreen: false)
        XCTAssertTrue(list.window(for: w1) === two, "no window is brought to the front")
        XCTAssertTrue(list.window(for: w1, asked: one) === one, "the system brings that one")
        XCTAssertEqual(app.windows.count, 2)
    }

    func testANotificationOpensInExactlyOneWindow() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        two.select(s, session: "work", window: "w2")
        XCTAssertTrue(app.window(holding: "bw1", tab: nil, on: s) === one)
        XCTAssertTrue(app.window(holding: "bw3", tab: nil, on: s, asked: app.windowList.window(scene: "scene-2")) === two)
        let link = URL(string: "rexduo://agents")!
        app.openLink(link, in: one)
        XCTAssertFalse(one.agentsShown && two.agentsShown)
        XCTAssertEqual(app.windows.count, 2)
    }

    /// The sheet waits for another to go, and meanwhile the other window takes the tab: it doesn't come over
    /// a tab that shows elsewhere.
    func testARequestDoesNotComeInAWindowThatLostItsTab() throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        two.select(s, session: "work", window: "w2")
        XCTAssertTrue(one.openPane(s, session: "work", window: "w3", block: "bw3"))
        let asked = try XCTUnwrap(one.takeOpenRequest())
        one.select(s, session: "work", window: "w3", byUser: false)
        XCTAssertTrue(one.shows(asked))
        two.select(s, session: "work", window: "w3")
        XCTAssertTrue(one.selection == asked.selection && !one.holdsTab)
        XCTAssertFalse(one.shows(asked))
    }

    /// The sheet of a notification's request comes in the window that shows its tab, and a lock takes the
    /// requests of every window away.
    func testANotificationsRequestComesInTheWindowOfItsTab() async throws {
        let world = AppLockTests.World()
        let (app, s) = try app(lock: AppLock(on: true, parts: world.parts))
        await world.pass(app.lock)
        let one = app.front, two = second(app)
        two.select(s, session: "work", window: "w2")
        let a = show(app, one), b = show(app, two)
        await eventually { one.uiWindow === a && two.uiWindow === b }
        app.windowList.used(one)
        XCTAssertTrue(app.front === one)
        let route = try XCTUnwrap(PushRoute(userInfo: ["server": s.config.url, "session_id": "work", "window_id": "w2", "block_id": "bw2",
                                                       "ask": AgentChoiceTests.id]))
        let opened = await app.open(route, scene: "scene-2", timeout: 1)
        XCTAssertTrue(opened)
        await eventually { b.rootViewController?.presentedViewController is ChoiceSheetController }
        XCTAssertEqual(two.choices.shown?.query, .ask(AgentChoiceTests.id))
        XCTAssertNil(one.choices.shown)
        one.choices.present(s, .pane(session: "work", block: "bw1"), session: "work", block: "bw1", ChoiceDemo.parts("short"))
        await eventually { a.rootViewController?.presentedViewController is ChoiceSheetController }
        XCTAssertNotNil(two.choices.shown)
        AppLockTests.away(app.lock, world, 60)
        await eventually { a.rootViewController?.presentedViewController == nil && b.rootViewController?.presentedViewController == nil }
        XCTAssertNil(a.rootViewController?.presentedViewController)
        XCTAssertNil(b.rootViewController?.presentedViewController)
        world.answer(.passed)
        await world.settle()
        await finish(app)
    }

    /// The system may keep an old root for a while, and it still follows the tab: it may not take a
    /// pane, change one, or lose one that nobody shows.
    func testARootThatHasGoneTakesNoPane() async throws {
        let (app, s) = try app()
        let one = app.front, a = show(app, one)
        await eventually { self.host(app, s, "w1")?.window === a }
        let old = try XCTUnwrap(one.panes), key = TerminalHostPool.Key(server: s.id, session: "work", block: "bw1")
        let pane = try XCTUnwrap(host(app, s, "w1"))
        remove(a)
        await eventually { old.outOfWindow }
        XCTAssertTrue(old.outOfWindow && !old.mayTake(inWindow: false))

        // The next root has the pane; the old one asks for it.
        let b = show(app, one)
        await eventually { pane.window === b }
        XCTAssertTrue(pane.window === b && old.retired)
        let late = PaneHostView.Container(pane, key: key, pool: app.pool, windowPanes: old)
        app.pool.attach(late)
        XCTAssertTrue(!late.owns && pane.window === b && pane.windowPanes === one.panes)
        app.pool.detach(late)
        XCTAssertTrue(pane.window === b)

        // Its window is gone and there is no next one: nobody's pane stays nobody's, and one made for
        // it goes with it.
        do {
            let last = try XCTUnwrap(one.panes)
            remove(b)
            await eventually { app.pool.warm.contains(key) || app.pool.parked.contains(key) }
            let ask = PaneHostView.Container(pane, key: key, pool: app.pool, windowPanes: last)
            app.pool.attach(ask)
            XCTAssertFalse(ask.owns)
            XCTAssertTrue(pane.window == nil && (app.pool.warm.contains(key) || app.pool.parked.contains(key)), "it stays as it was")
            app.pool.detach(ask)
            XCTAssertTrue(app.pool.host(for: key) === pane)
            let other = TerminalHostPool.Key(server: s.id, session: "work", block: "bw3")
            let made = TerminalHost(stream: TerminalStream(control: s.control, sessionID: "work", blockID: "bw3"), sizing: .mirror,
                                    fontSize: 12, theme: ThemeStore.fallback)
            app.pool.add(made, for: other)
            let its = PaneHostView.Container(made, key: other, pool: app.pool, windowPanes: last)
            app.pool.attach(its)
            XCTAssertFalse(its.owns)
            app.pool.detach(its)
            XCTAssertNil(app.pool.host(for: other))
        }
        await finish(app)
    }

    /// A tab picked in a window that is off the screen: its pane stays with the window that shows it,
    /// and moves only when that window is back.
    func testAWindowOffTheScreenTakesItsPaneWhenItIsBack() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        one.select(s, session: "work", window: "w1")
        two.select(s, session: "work", window: "w2")
        let a = show(app, one), b = show(app, two)
        await eventually { self.host(app, s, "w1")?.window === a && self.host(app, s, "w2")?.window === b }
        let pane = try XCTUnwrap(host(app, s, "w1")), key = TerminalHostPool.Key(server: s.id, session: "work", block: "bw1")
        app.windowList.set(two, onScreen: false)
        let c = PaneHostView.Container(pane, key: key, pool: app.pool, windowPanes: two.panes)
        var applied = 0
        c.applyLate = { _ in applied += 1 }
        b.addSubview(c)
        app.pool.attach(c)
        XCTAssertTrue(!c.owns && pane.window === a && applied == 0)
        app.windowList.set(two, onScreen: true)
        XCTAssertTrue(c.owns && pane.window === b)
        XCTAssertEqual(applied, 1, "told then what the view wants of it")
        app.pool.detach(c)
        c.removeFromSuperview()
        await finish(app)
    }

    // MARK: New windows

    /// Stands in for the system: `come` makes the window that was asked for.
    private func ask(_ app: AppModel) -> (asked: () -> Int, fail: () -> Void) {
        var count = 0, failed: () -> Void = {}
        app.windowList.activate = { _, _, f in
            count += 1
            failed = f
        }
        return ({ count }, { failed() })
    }

    /// The window that was asked for is there.
    private func asked(_ app: AppModel, _ id: String = "scene-2", active: Bool = false) -> WindowModel {
        if let ticket = app.windowList.ticket { app.windowList.requested(ticket.id, by: id) }
        return second(app, id, active: active)
    }

    /// A window the system brings back by itself, before the one that was asked for.
    func testAWindowThatWasNotAskedForTakesNoTicket() throws {
        let (app, s) = try app()
        let one = app.front
        _ = ask(app)
        one.offersNewWindow = true
        let tab = try XCTUnwrap(one.selection)
        one.openNewWindow(moving: tab)
        let other = second(app, "scene-restored")
        XCTAssertNotEqual(other.selection, tab)
        XCTAssertEqual(one.selection, tab)
        XCTAssertNotNil(app.windowList.ticket)
        other.select(s, session: "work", window: "w3")
        let two = self.asked(app, "scene-3")
        XCTAssertEqual(two.selection, tab)
        XCTAssertNotEqual(one.selection, tab)
        XCTAssertNil(app.windowList.ticket)
    }

    /// The menu too, before there is a computer whose keys it could read.
    func testTheMenuOffersANewWindowWithNoComputer() throws {
        let app = AppModel(prefs: Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "SeveralWindowsTests-\(UUID().uuidString)"))),
                           connect: false)
        XCTAssertFalse(AppShortcutCommands.list(app).contains { $0.command == .newWindow })
        app.front.offersNewWindow = true
        XCTAssertTrue(AppShortcutCommands.list(app).contains { $0.command == .newWindow })
    }

    func testAWindowIsOfferedOnlyWhereTwoLieSideBySide() throws {
        XCTAssertTrue(NewWindow.offered(severalWindows: true, inline: true))
        XCTAssertFalse(NewWindow.offered(severalWindows: true, inline: false), "the Duo's outer screen, a narrow window")
        XCTAssertFalse(NewWindow.offered(severalWindows: false, inline: true), "an iPhone on its side")

        let (app, s) = try app()
        let one = app.front, asked = ask(app)
        let chord = try XCTUnwrap(KeyChord(spelling: "shift+cmd+n"))
        func command(_ c: KeyChord) -> RexCommand? {
            if case .command(let c)? = s.keymap.resolve([c])?.1 { c } else { nil }
        }
        func rows() -> [String] {
            var copy = GoToSource.Copy()
            GoToCommands.add(app.servers, target: GoToTarget(serverID: s.id, sessionID: "work", windowID: "w1", blockID: "bw1"),
                             waitingCount: 0, windows: one.offersNewWindow, into: &copy)
            return copy.items.map(\.title)
        }
        func chip() -> TabChip {
            TabChip.of(s.views["work"]!.windows[0], position: 1, count: 4, server: s, active: true, block: nil, strip: nil,
                       newWindow: one.offersNewWindow)
        }
        // Not offered: no row, and the key is the terminal's.
        XCTAssertNil(s.keymap.resolve([chord]))
        XCTAssertFalse(AppShortcutCommands.list(app).contains { $0.command == .newWindow })
        XCTAssertFalse(rows().contains(NewWindow.title) || rows().contains(NewWindow.moveTitle))
        XCTAssertFalse(chip().menu.contains(.moveToNewWindow))
        one.openNewWindow()
        XCTAssertEqual(asked.asked(), 0)

        one.offersNewWindow = true
        XCTAssertEqual(command(chord), .newWindow)
        XCTAssertTrue(AppShortcutCommands.list(app).contains { $0.command == .newWindow })
        XCTAssertTrue(rows().contains(NewWindow.title) && rows().contains(NewWindow.moveTitle))
        XCTAssertTrue(chip().menu.contains(.moveToNewWindow))
        let new = try XCTUnwrap(KeyChord(spelling: "cmd+n")), close = try XCTUnwrap(KeyChord(spelling: "cmd+w"))
        XCTAssertEqual(command(new), .newSession)
        XCTAssertEqual(command(close), .closePane)

        // Folded: the window in use offers none any more.
        one.offersNewWindow = false
        XCTAssertNil(s.keymap.resolve([chord]))
    }

    /// The tab leaves the first window only once the new one is there, and the keys with it.
    func testATabMovesToANewWindow() throws {
        let (app, s) = try app()
        let one = app.front, asked = ask(app)
        one.offersNewWindow = true
        one.select(s, session: "work", window: "w2")
        one.select(s, session: "work", window: "w1")
        let tab = try XCTUnwrap(one.selection)
        one.openNewWindow(moving: tab)
        one.openNewWindow(moving: tab)
        XCTAssertEqual(asked.asked(), 1, "one at a time")
        XCTAssertEqual(one.selection, tab, "nothing moves before it is there")
        let two = self.asked(app)
        XCTAssertTrue(app.front === two)
        XCTAssertEqual(two.selection, tab)
        XCTAssertTrue(two.holdsTab && one.holdsTab)
        XCTAssertEqual(one.selection?.windowID, "w2", "on to its next tab, as after a close")
        XCTAssertNil(app.windowList.ticket)

        // The session's only tab: the first window is empty then.
        s.views["work"] = tabs(["w1"], revision: 2)
        app.windowList.sceneGone(two)
        one.select(s, session: "work", window: "w1")
        one.openNewWindow(moving: tab)
        let three = self.asked(app, "scene-3")
        XCTAssertEqual(three.selection, tab)
        XCTAssertNil(one.selection)
    }

    /// What is typed as the tab leaves goes to it in its new window, never to the tab left behind.
    func testTheTabLeftBehindGetsNoKeysAfterAMove() async throws {
        let (app, s) = try app()
        let one = app.front
        _ = ask(app)
        let a = show(app, one)
        await eventually { self.host(app, s, "w1")?.window === a }
        // The root says no: this simulator shows one window.
        one.offersNewWindow = true
        // The system still draws the old one as active when the new one comes.
        one.activeAppearance = true
        one.openNewWindow(moving: one.selection)
        XCTAssertNotNil(app.windowList.ticket)
        let two = self.asked(app), b = show(app, two)
        await eventually { self.host(app, s, "w1")?.window === b && one.current != nil }
        XCTAssertTrue(host(app, s, "w1")?.window === b)
        let next = try XCTUnwrap(one.selection?.windowID)
        await eventually { self.host(app, s, next)?.window === a }
        XCTAssertEqual(host(app, s, next)?.otherWindowInUse, true, "takes no keyboard")
        XCTAssertEqual(host(app, s, "w1")?.otherWindowInUse, false)
        await finish(app)
    }

    func testANewWindowNeverShowsTheAskersTab() throws {
        let (app, s) = try app()
        let one = app.front
        _ = ask(app)
        one.offersNewWindow = true
        s.views["work"] = tabs(["w1"], revision: 2)
        one.openNewWindow()
        let two = self.asked(app)
        XCTAssertNil(two.selection)
        XCTAssertEqual(one.selection?.windowID, "w1")
    }

    func testAWindowTheSystemRefusesOrNeverMakesChangesNothing() async throws {
        let (app, _) = try app()
        let one = app.front, asked = ask(app), tab = one.selection
        one.offersNewWindow = true
        one.openNewWindow(moving: tab)
        asked.fail()
        XCTAssertEqual(Notice.shared.message, "A new window can't open here.")
        XCTAssertNil(app.windowList.ticket)
        app.windowList.ticketLife = .milliseconds(20)
        one.openNewWindow(moving: tab)
        XCTAssertNotNil(app.windowList.ticket)
        await eventually { app.windowList.ticket == nil }
        XCTAssertNil(app.windowList.ticket)
        XCTAssertEqual(one.selection, tab)
    }

    func testTheWindowWithoutTheTabSaysWhereItIsAndShowsItHere() async throws {
        let (app, s) = try app()
        let one = app.front, two = second(app)
        two.select(s, session: "work", window: "w1")
        let a = show(app, one)
        XCTAssertTrue(Hosted.setAccessibility(on: true))
        defer { _ = Hosted.setAccessibility(on: false) }
        func element(_ label: String) -> NSObject? { Hosted.accessibilityElements(in: a).first { $0.accessibilityLabel == label } }
        await eventually { element("Show Here") != nil }
        XCTAssertNotNil(element("This tab is open in another window."))
        XCTAssertNil(host(app, s, "w1"), "no terminal is made for it")
        XCTAssertEqual(element("Show Here")?.accessibilityActivate(), true)
        await eventually { one.holdsTab && self.host(app, s, "w1")?.window === a }
        XCTAssertTrue(one.holdsTab && !two.holdsTab)
        XCTAssertTrue(host(app, s, "w1")?.window === a)
        await finish(app)
    }

    func testASecondWindowOfATestLaunchNeedsAThrowawaySession() {
        XCTAssertEqual(SecondWindow.label("zz-test"), "zz-test")
        for real in ["work", "", "z", "ZZ-test", " zz-test"] { XCTAssertNil(SecondWindow.label(real)) }
        XCTAssertNil(SecondWindow.label(nil))
    }

    // MARK: Coming back

    func testALaterWindowShowsItsOwnTabElseOneNobodyShows() throws {
        let (app, s) = try app()
        for t in ["w4", "w2", "w1"] { app.front.select(s, session: "work", window: t) }
        func sel(_ t: String) -> Selection { Selection(serverID: s.id, sessionID: "work", windowID: t) }
        func pick(_ last: Selection?) -> LaunchTab.Pick {
            let w = WindowModel(app: app, later: true)
            w.ownTab = last
            return app.launchTab(for: w).leftover(recent: app.recentTabs)
        }
        XCTAssertEqual(pick(sel("w3")), .show(sel("w3")))
        XCTAssertEqual(pick(sel("w1")), .show(sel("w2")), "the first window shows its own")
        XCTAssertEqual(pick(nil), .show(sel("w2")))
        s.views["work"] = tabs(["w1"], revision: 2)
        XCTAssertEqual(pick(sel("w3")), .none, "nothing is left: it stays empty")
    }

    func testAWindowsTabIsKeptByItsScene() throws {
        let (app, s) = try app()
        let two = second(app)
        two.select(s, session: "work", window: "w3")
        XCTAssertEqual(app.prefs.windowTabs["scene-2"]?.windowID, "w3")
        XCTAssertNil(app.prefs.windowTabs["scene-1"])
    }

    /// Every window was let go of, and one comes back first that isn't the last that went.
    func testTheLastWindowThatWentGivesAnotherSceneItsOwnTab() async throws {
        let (app, s) = try app()
        let screen = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        defer { screen.windowScene = nil }
        let list = app.windowList, one = app.front, here = try XCTUnwrap(screen.windowScene?.session.persistentIdentifier)
        list.allowed = { true }
        one.sceneID = here
        let two = second(app)
        one.select(s, session: "work", window: "w4")
        one.select(s, session: "work", window: "w1")
        two.select(s, session: "work", window: "w2")
        list.sceneGone(one)
        list.sceneGone(two)
        let back = list.take()
        XCTAssertTrue(back === two && back.selection?.windowID == "w2")
        list.found(screen, for: back)
        XCTAssertEqual(back.selection?.windowID, "w1", "its own")
        XCTAssertEqual(back.sceneID, here)

        // The same scene goes on where it was, wherever that is by now.
        list.sceneGone(back)
        app.prefs.windowTabs[here] = Selection(serverID: s.id, sessionID: "work", windowID: "w3")
        XCTAssertTrue(list.take() === back)
        list.found(screen, for: back)
        XCTAssertEqual(back.selection?.windowID, "w1")
    }

    /// Its root was found just before its scene went: what `found` still has to say comes after that.
    func testAWindowThatClosedDoesNotJoinAgain() async throws {
        let (app, _) = try app()
        let screen = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        defer { screen.windowScene = nil }
        app.windowList.allowed = { true }
        let two = second(app)
        app.windowList.found(screen, for: two)
        app.windowList.sceneGone(two)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(app.windows.count == 1 && app.front !== two)
    }

    /// Twenty in a row leave what one does. Each goes as the system lets go of a scene: the root is
    /// still in its window, and nothing but the app's own references keeps either.
    func testWindowsThatCloseLeaveNothing() async throws {
        let (app, s) = try app()
        let one = app.front, a = show(app, one)
        await eventually { self.host(app, s, "w1")?.window === a }
        // As on a device that shows several: a window's look is watched only there.
        app.windowList.allowed = { true }
        struct Weak { weak var window: WindowModel?; weak var panes: WindowPanes? }
        var made: [Weak] = []
        var streams = Set<ObjectIdentifier>()
        for i in 0..<20 {
            let two = second(app, "scene-\(i + 2)")
            two.select(s, session: "work", window: "w2")
            var b: UIWindow? = show(app, two)
            await eventually { self.host(app, s, "w2")?.window === b }
            app.windowList.found(b!, for: two)
            // `found` says the rest a turn later.
            try await Task.sleep(for: .milliseconds(50))
            if let h = host(app, s, "w2") { streams.insert(ObjectIdentifier(h.stream)) }
            made.append(Weak(window: two, panes: two.panes))
            app.windowList.sceneGone(two)
            screens.removeAll { $0 === b }
            b?.isHidden = true
            b?.windowScene = nil
            b = nil
            XCTAssertTrue(app.front === one && app.windows.count == 1)
        }
        await eventually { made.count { $0.window != nil || $0.panes != nil } <= 1 }
        XCTAssertLessThanOrEqual(made.count { $0.window != nil || $0.panes != nil }, 1)
        XCTAssertEqual(streams.count, 1, "one terminal, handed on")
        await eventually { GhosttyRenderThread.shared.paneCount <= self.panesBefore + 2 }
        XCTAssertLessThanOrEqual(GhosttyRenderThread.shared.paneCount, panesBefore + 2)
        XCTAssertEqual(one.selection?.windowID, "w1")
        await finish(app)
    }
}
