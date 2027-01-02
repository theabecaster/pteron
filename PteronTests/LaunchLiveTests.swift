import GlanceModel
import os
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
        letGoOfTheKeyboard()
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

    /// UIKit keeps the last responder, and its pane with it, until another takes the keyboard.
    private func letGoOfTheKeyboard() {
        UIResponder.rexCurrentFirstResponder()?.resignFirstResponder()
        let scratch = UITextField()
        window.addSubview(scratch)
        scratch.becomeFirstResponder()
        scratch.resignFirstResponder()
        scratch.removeFromSuperview()
    }

    @MainActor
    private struct Rig {
        let app: AppModel
        let server: ServerConnection
        let panes: WindowPanes
        var w: WindowModel { app.front }
        func sel(_ tab: String) -> Selection { Selection(serverID: server.id, sessionID: "work", windowID: tab) }
    }

    /// A launch with the tab `w1` on screen and no pane yet. `loadsLater`: its session is read after the tab is chosen.
    private func rig(lock: AppLock? = nil, blocks: [String] = ["bw1"], loadsLater: Bool = false) throws -> Rig {
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "LaunchLiveTests-\(UUID().uuidString)")))
        let app = AppModel(prefs: prefs, connect: false, lock: lock)
        let s = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                 prefs: prefs, notifier: app.notifier, deviceID: "a1b2c3d4")
        app.servers.append(s)
        s.sessions = [SessionEntry(id: "work", label: "work")]
        let view = CloseNextTests.view("work", ["w1", "w2"], blocks: ["w1": blocks])
        if !loadsLater { s.views["work"] = view }
        s.phase = .online
        s.synced = true
        app.front.selection = Selection(serverID: s.id, sessionID: "work", windowID: "w1")
        if loadsLater { s.views["work"] = view }
        let panes = WindowPanes()
        app.front.panes = panes
        app.front.uiWindow = window
        return Rig(app: app, server: s, panes: panes)
    }

    private static let welcome: [UInt8] = [0x81] + [UInt8](repeating: 0xAB, count: 16) + [0, 0, 0] + [0x60, 0xEA, 0, 0] + [7, 0, 0, 0, 0, 0, 0, 0]

    /// A pane on screen with a screen of its own, its stream live and still behind its fence.
    private func pane(_ r: Rig, _ block: String = "bw1") async throws -> TerminalHost {
        let stream = TerminalStream(control: r.server.control, sessionID: "work", blockID: block)
        let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        // It has no control connection here.
        host.isCurrent = { stream.isLive && !stream.fence.isUp }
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

    /// The frames a pane is asked for, on the display when the test says so.
    @MainActor
    private final class Display {
        private(set) var due: [@MainActor (Bool) -> Void] = []
        private(set) var asked = 0

        init(_ host: TerminalHost) {
            host.drawLive = { [weak self, weak host] shown in
                self?.due.append(shown)
                self?.asked += 1
                host?.term.setCatchingUp(false, hold: false)
            }
        }

        /// `really`: the display said so. False: the frame must have been there by now.
        func show(really: Bool = true) {
            let now = due
            due = []
            for shown in now { shown(really) }
        }
    }

    /// Counts the word that the tab is live.
    @MainActor
    private final class Word {
        private(set) var told = 0
        init(_ w: WindowModel) { w.launchLive.whenLive { [weak self] in self?.told += 1 } }
    }

    /// Everything but the frame's being on the display.
    private func drawn(_ r: Rig) async throws -> (host: TerminalHost, display: Display, word: Word) {
        let host = try await pane(r), display = Display(host), word = Word(r.w)
        await isCurrent(host)
        XCTAssertEqual(display.asked, 1)
        await pause()
        XCTAssertEqual(word.told, 0, "not on the display yet")
        return (host, display, word)
    }

    // MARK: Live

    /// A screen behind the fence may be old: only the current one counts, and it is said once it is on the display.
    func testALivePaneIsToldOnce() async throws {
        for loadsLater in [false, true] {
            let r = try rig(loadsLater: loadsLater), host = try await pane(r), word = Word(r.w)
            r.w.launchLive.look()
            await pause()
            XCTAssertEqual(word.told, 0, "not current yet")
            await isCurrent(host)
            await wait("the word") { word.told == 1 }
            XCTAssertEqual(host.liveFrame, .shown)
            r.w.launchLive.look()
            await pause()
            XCTAssertEqual(word.told, 1)
        }
    }

    func testAFrameThatIsOnlyHandedOverIsNotSeen() async throws {
        let r = try rig(), (_, display, word) = try await drawn(r)
        display.show()
        await wait("the word") { word.told == 1 }
        XCTAssertEqual(display.asked, 1, "one frame did")
    }

    /// The pane was faster than the splash.
    func testOneThatCameBeforeAnybodyAskedIsKept() async throws {
        let r = try rig(), host = try await pane(r)
        await isCurrent(host)
        await wait("the frame") { host.liveFrame == .shown }
        XCTAssertEqual(Word(r.w).told, 1)
    }

    /// The stream fell behind while its frame was on its way: the next current one counts.
    func testAPaneThatFellBehindMeanwhileIsAskedAgain() async throws {
        let r = try rig(), (host, display, word) = try await drawn(r)
        host.stream.fence.raise(exact: true)
        display.show()
        await pause()
        XCTAssertEqual(word.told, 0)
        host.stream.fence.arrived()
        await wait("the next frame") { display.asked == 2 }
        display.show()
        await wait("the word") { word.told == 1 }
    }

    /// Behind a fence that nobody sees, which the pane isn't told of.
    func testAPaneThatIsQuietlyBehindIsNotLive() async throws {
        let r = try rig(), (host, display, word) = try await drawn(r)
        host.stream.fence.raise(exact: true, quietly: true)
        XCTAssertTrue(host.hasLiveScreen)
        display.show()
        await pause()
        XCTAssertEqual(word.told, 0)
        XCTAssertEqual(host.liveFrame, .due, "another one is asked for")
    }

    /// Current when its frame was on the display, and behind by the time the splash asks.
    func testOneThatWasLiveAndIsBehindIsNotLive() async throws {
        let r = try rig(), host = try await pane(r)
        await isCurrent(host)
        await wait("the frame") { host.liveFrame == .shown }
        host.stream.fence.raise(exact: true, quietly: true)
        XCTAssertEqual(Word(r.w).told, 0)
    }

    private func quietlyBehindAndBack(_ host: TerminalHost) async {
        host.stream.fence.raise(exact: true, quietly: true)
        XCTAssertFalse(host.isCurrent())
        host.stream.fence.arrived()
        await wait("the quiet fence down") { host.isCurrent() }
    }

    /// That frame is from before the fence, and the pane is current again by the time it is seen.
    func testAFrameFromBeforeAQuietFenceDoesNotCount() async throws {
        let r = try rig(), (host, display, word) = try await drawn(r)
        await quietlyBehindAndBack(host)
        display.show()
        await pause()
        XCTAssertEqual(word.told, 0)
        XCTAssertEqual(host.liveFrame, .due, "another one is asked for")
    }

    /// The same where it was seen before the fence, and the splash asks after it.
    func testAFrameSeenBeforeAQuietFenceDoesNotCountAfterIt() async throws {
        let r = try rig(), host = try await pane(r)
        await isCurrent(host)
        await wait("the frame") { host.liveFrame == .shown }
        await quietlyBehindAndBack(host)
        XCTAssertEqual(Word(r.w).told, 0)
    }

    func testAFrameFromBeforeThePaneMovedDoesNotCount() async throws {
        let moves: [(Rig, TerminalHost) -> Void] = [
            { _, host in
                let place = host.superview
                host.removeFromSuperview()
                place?.addSubview(host)
            },
            { r, host in
                let key = TerminalHostPool.Key(server: r.server.id, session: "work", block: "bw1"), other = WindowPanes()
                other.take(host, key: key)
                r.panes.take(host, key: key)
                r.panes.screenNews()
            },
        ]
        for (n, move) in moves.enumerated() {
            let r = try rig(), (host, display, word) = try await drawn(r)
            move(r, host)
            XCTAssertTrue(host.isCurrent())
            XCTAssertNotEqual(host.liveFrame, .shown)
            let asked = display.asked
            display.show()
            await pause()
            XCTAssertEqual(word.told, 0, "\(n)")
            XCTAssertEqual(asked, 1, "\(n)")
        }
    }

    /// The app, or its window, was away: the screen may be behind, which nobody sees yet.
    func testOnTheReturnToTheFrontTheFrameIsAskedForOnceThePaneIsCurrent() async throws {
        let r = try rig(), (host, display, word) = try await drawn(r)
        host.setWindowAway(true)
        host.setWindowAway(false)
        XCTAssertFalse(host.stream.isCurrent)
        XCTAssertEqual(display.asked, 1)
        display.show()
        await pause()
        XCTAssertEqual(word.told, 0)
    }

    // MARK: On the display

    /// The GPU is done with the frame, and the display says nothing: enough for the saved text, not for the splash.
    func testAFrameTheDisplayDoesNotSpeakOfHurriesNothing() async throws {
        let r = try rig(), (host, display, word) = try await drawn(r)
        display.show(really: false)
        await pause()
        XCTAssertEqual(word.told, 0)
        XCTAssertEqual(host.liveFrame, .due, "another one is asked for")
    }

    /// It may never say that it showed one. Two more frames are drawn for the splash, and then one for each news of the screen.
    func testFramesThatAreNotSeenAreAskedForAgainOnlyTwiceInARow() async throws {
        let r = try rig(), (host, display, word) = try await drawn(r)
        for n in 1...3 {
            display.show(really: false)
            await pause()
            XCTAssertEqual(host.liveFrame, n < 3 ? .due : .drawn, "\(n)")
            // With a connection the splash's own question would be answered like this.
            if n < 3 { host.askForLiveFrame() }
        }
        XCTAssertEqual(display.asked, 3)
        r.panes.screenNews()
        await wait("the question") { host.liveFrame == .due }
        host.askForLiveFrame()
        display.show(really: false)
        await pause()
        XCTAssertEqual(host.liveFrame, .drawn, "one for each news")
        XCTAssertEqual(word.told, 0)
        r.panes.screenNews()
        await wait("the question") { host.liveFrame == .due }
        host.askForLiveFrame()
        display.show()
        await wait("the word") { word.told == 1 }
    }

    func testTheSavedTextDoesNotWaitForTheDisplaysWord() async throws {
        let r = try rig()
        r.w.saved = saved(r)
        let host = try await pane(r), display = Display(host), word = Word(r.w)
        await isCurrent(host)
        display.show(really: false)
        await wait("the saved text to go") { r.w.saved == nil }
        await pause()
        XCTAssertEqual(word.told, 0)
    }

    /// A display that says nothing at all, or never that it showed a frame: the opening is the plain one, to its end.
    func testADisplayThatNeverSpeaksLeavesThePlainOpening() async throws {
        for givesUp in [false, true] {
            let r = try rig(), host = try await pane(r), display = Display(host)
            r.w.launchLive.look()
            let splash = LaunchSplashView(frame: window.bounds)
            window.addSubview(splash)
            splash.layoutIfNeeded()
            let kit = try StickerPeelKit(), scale = window.traitCollection.displayScale
            try XCTSkipUnless(kit.artScale == scale, "the art isn't at this screen's scale")
            let timeline = StickerPeelTimeline(art: splash.artRect, size: splash.bounds.size, outline: LaunchArt.silhouette)
            let t0 = CACurrentMediaTime() + 0.3
            let renderer = try StickerPeelRenderer.make(kit: kit, timeline: timeline, scale: scale, t0: t0, slow: 1) { _ in }
            var opened: CFTimeInterval?, ended: CFTimeInterval?
            splash.hold(opens: { opened = CACurrentMediaTime() }, completion: { ended = CACurrentMediaTime() })
            splash.animate(t0: t0, renderer: renderer, content: nil, live: r.w.launchLive)
            await isCurrent(host)
            while ended == nil, CACurrentMediaTime() < t0 + 3 {
                XCTAssertNil(splash.running?.pace.hurried)
                if givesUp {
                    display.show(really: false)
                    try? await Task.sleep(for: .milliseconds(50))
                    // With a connection the splash's own question would be answered like this.
                    if host.liveFrame == .due { host.askForLiveFrame() }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(display.asked, givesUp ? 3 : 1)
            let start = StickerPeelTimeline.flightStart, end = start + LaunchSplashView.metalIris
            XCTAssertEqual(opened ?? 0, t0 + start, accuracy: 0.25)
            XCTAssertEqual(ended ?? 0, t0 + end, accuracy: 0.25)
            XCTAssertNil(splash.superview)
        }
    }

    /// The word may come after it was given up, and each is told once.
    func testTheWordOfAFrame() {
        let told = OSAllocatedUnfairLock(initialState: [Bool]())
        func word(_ body: (FrameWord) -> Void) -> [Bool] {
            told.withLock { $0 = [] }
            body(FrameWord { really in told.withLock { $0.append(really) } })
            return told.withLock { $0 }
        }
        XCTAssertEqual(word { $0.shown(); $0.shown(); $0.givenUp() }, [true])
        XCTAssertEqual(word { $0.givenUp(); $0.givenUp() }, [false])
        XCTAssertEqual(word { $0.givenUp(); $0.shown(); $0.givenUp() }, [false, true])
    }

    func testAPaneInAnotherWindowIsNotThisOnes() async throws {
        let r = try rig(), (host, display, word) = try await drawn(r), other = UIWindow(frame: window.bounds)
        other.windowScene = window.windowScene
        other.isHidden = false
        defer { other.isHidden = true }
        r.w.uiWindow = other
        display.show()
        await pause()
        XCTAssertTrue(host.window === window)
        XCTAssertEqual(word.told, 0)
    }

    func testUnderAnEarlyPictureAlsoOneThatFadesItWaits() async throws {
        let r = try rig(), (host, display, word) = try await drawn(r)
        let picture = EarlyPictureView(.init(image: UIImage(), size: CGSize(width: 360, height: 300), cursorRow: 3, rowHeight: 15),
                                       paneWidth: 360, coversScreen: false, background: .black)
        host.early.leaving = picture
        display.show()
        await pause()
        XCTAssertEqual(word.told, 0)
        host.early.leaving = nil
        host.windowPanes?.screenNews()
        await wait("the word") { word.told == 1 }
    }

    private func saved(_ r: Rig) -> WindowModel.SavedView {
        .init(tab: SavedTab(selection: r.sel("w1"), address: r.server.config.url, active: "bw1", title: "zsh", canvas: .zero,
                            reach: 0, look: .init(font: "", size: 12), date: Date(),
                            panes: [.init(block: "bw1", rect: nil, text: "old", cols: 40, rows: 10)]))
    }

    /// The pane has been seen, and the text lies over it as the splash asks: a finger can hold it there.
    func testASavedTextThatStaysIsWaitedFor() async throws {
        let r = try rig(), host = try await pane(r)
        await isCurrent(host)
        await wait("the frame") { host.liveFrame == .shown }
        r.w.saved = saved(r)
        let word = Word(r.w)
        XCTAssertEqual(host.liveFrame, .shown)
        XCTAssertEqual(word.told, 0)
        r.w.saved = nil
        XCTAssertEqual(word.told, 1)
    }

    /// The saved text goes by the same frame, and only then is the live screen seen.
    func testUnderTheSavedTextItWaitsForThatToGo() async throws {
        let r = try rig()
        r.w.saved = saved(r)
        let host = try await pane(r), display = Display(host)
        var told: [Bool] = []
        r.w.launchLive.whenLive { told.append(r.w.saved == nil) }
        await isCurrent(host)
        await pause()
        XCTAssertNotNil(r.w.saved)
        XCTAssertEqual(told, [])
        display.show()
        await wait("the word") { !told.isEmpty }
        XCTAssertEqual(told, [true])
        XCTAssertEqual(display.asked, 1)
    }

    /// A pane that nobody waits to see draws nothing for it.
    func testWithNobodyWaitingNoFrameIsAskedFor() async throws {
        let r = try rig(), host = try await pane(r), display = Display(host)
        r.w.launchLive.end()
        await isCurrent(host)
        await pause()
        XCTAssertEqual(display.asked, 0)
        XCTAssertEqual(host.liveFrame, .none)
    }

    // MARK: The benchmark's marks

    /// The details of the marks of one name.
    private func marks(_ name: String, _ body: () async throws -> Void) async rethrows -> [String] {
        let heard = OSAllocatedUnfairLock(initialState: [String]())
        LinkMarks.heard.withLock { $0 = { mark, detail in if mark == name { heard.withLock { $0.append(detail) } } } }
        defer { LinkMarks.heard.withLock { $0 = nil } }
        try await body()
        return heard.withLock { $0 }
    }

    /// Not the one from before a quiet fence, which the splash refuses too: the one that it asks for instead.
    func testOnlyAFrameThatCountsIsMarkedAsShown() async throws {
        let r = try rig(), (host, display, word) = try await drawn(r)
        await quietlyBehindAndBack(host)
        let old = await marks("shown") {
            display.show()
            await pause()
        }
        XCTAssertEqual(old, [])
        let new = await marks("shown") {
            host.askForLiveFrame()
            display.show()
            await wait("the word") { word.told == 1 }
        }
        XCTAssertEqual(new, ["bw1"])
    }

    /// Another pane of the tab may have its screen first.
    func testARestoredScreensMarkNamesItsPane() async throws {
        let source = GhosttyCore(cols: 80, rows: 24)
        source.feed(Array("text".utf8))
        source.sync()
        let snapshot = try XCTUnwrap(source.encodeSnapshot()), r = try rig(), host = try await pane(r)
        let restored = await marks("restored") {
            XCTAssertTrue(host.streamGhosttySnapshot(.begin))
            snapshot.withUnsafeBufferPointer { XCTAssertTrue(host.streamGhosttySnapshot(.bytes($0))) }
            XCTAssertTrue(host.streamGhosttySnapshot(.end(complete: true)))
            host.term.core.sync()
            await pause()
        }
        XCTAssertEqual(restored, ["bw1"])
    }

    // MARK: Not to hurry

    /// Each of them between the frame and its being on the display, and none is forgotten.
    private func checkItTakesItsTime(after change: (Rig) throws -> Void, line: UInt = #line) async throws {
        let r = try rig(), (_, display, word) = try await drawn(r)
        try change(r)
        display.show()
        await pause()
        r.w.launchLive.look()
        await pause()
        XCTAssertEqual(word.told, 0, line: line)
        XCTAssertFalse(r.w.launchLive.isWaiting, line: line)
    }

    func testAnotherTabAlsoOneThatWasLeftAgainTakesItsTime() async throws {
        try await checkItTakesItsTime { $0.w.selection = $0.sel("w2") }
        try await checkItTakesItsTime {
            $0.w.selection = $0.sel("w2")
            $0.w.selection = $0.sel("w1")
        }
        try await checkItTakesItsTime {
            $0.w.selection = nil
            $0.w.selection = $0.sel("w1")
        }
    }

    func testAnotherPaneOfTheTabTakesItsTime() async throws {
        let r = try rig(blocks: ["bw1", "b2"])
        r.app.focusedPane["w1"] = "bw1"
        let (_, display, word) = try await drawn(r)
        r.app.focusedPane["w1"] = "b2"
        r.app.focusedPane["w1"] = "bw1"
        display.show()
        await pause()
        XCTAssertEqual(word.told, 0)
        XCTAssertFalse(r.w.launchLive.isWaiting)
    }

    /// Its session can't be read for a moment, or it is drawn as something else than a terminal.
    func testAPaneThatIsGoneForAMomentTakesItsTime() async throws {
        let none: [SessionView?] = [nil, SessionView(["revision": 2, "session_id": "work", "label": "work", "active_window_id": "w1", "windows": [
            ["window_id": "w1", "layers": [["kind": "tiled", "blocks": [["block_id": "bw1", "creator_name": "com.superlogical.browser"] as JSONObject]] as JSONObject]] as JSONObject,
        ]])]
        for view in none {
            try await checkItTakesItsTime {
                let before = $0.server.views["work"]
                $0.server.views["work"] = view
                $0.server.views["work"] = before
            }
        }
    }

    /// The same before anybody has looked for the pane. In its place there is nothing for a moment, or another pane.
    func testAPaneThatWasGoneBeforeTheFirstLookTakesItsTimeToo() async throws {
        for loadsLater in [false, true] {
            for meanwhile in [nil, CloseNextTests.view("work", ["w1", "w2"], blocks: ["w1": ["b9"]])] {
                let r = try rig(loadsLater: loadsLater), before = r.server.views["work"]
                r.server.views["work"] = meanwhile
                r.server.views["work"] = before
                XCTAssertEqual(r.w.selection, r.sel("w1"))
                let host = try await pane(r), word = Word(r.w)
                await isCurrent(host)
                await pause()
                XCTAssertEqual(word.told, 0, "\(loadsLater) \(meanwhile == nil)")
                XCTAssertFalse(r.w.launchLive.isWaiting, "\(loadsLater) \(meanwhile == nil)")
            }
        }
    }

    func testATabThatAnotherWindowHadForAMomentTakesItsTime() async throws {
        let r = try rig(), one = r.w, (host, display, word) = try await drawn(r)
        let two = second(r), panes = WindowPanes(), key = TerminalHostPool.Key(server: r.server.id, session: "work", block: "bw1")
        two.panes = panes
        two.select(r.server, session: "work", window: "w1")
        XCTAssertFalse(one.holdsTab)
        panes.take(host, key: key)
        two.select(r.server, session: "work", window: "w2")
        r.panes.take(host, key: key)
        display.show()
        await pause()
        XCTAssertEqual(word.told, 0)
        XCTAssertFalse(one.launchLive.isWaiting)
        r.app.windowList.sceneGone(two)
    }

    private func second(_ r: Rig, scene: String = "scene-2") -> WindowModel {
        let w = WindowModel(app: r.app, later: true)
        w.rooted = true
        w.sceneID = scene
        r.app.windowList.join(w)
        return w
    }

    func testALinkOrANotificationStillToBeOpenedTakesItsTime() async throws {
        try await checkItTakesItsTime { r in
            Task { await r.app.open(PushRoute(server: "https://attic-rex.tail1234.ts.net", sessionID: "x"), timeout: 1) }
            RunLoop.main.run(until: Date() + 0.05)
        }
        try await checkItTakesItsTime { $0.app.openLink(DeepLink.waiting.url) }
    }

    /// It opens the app, which it has done by then.
    func testTheLinkThatOnlyOpensTheAppChangesNothing() async throws {
        let r = try rig(), (_, display, word) = try await drawn(r)
        r.app.openLink(DeepLink.open.url)
        display.show()
        await wait("the word") { word.told == 1 }
    }

    /// Under something of the app's nobody sees the pane. It counts once that has gone.
    func testUnderASheetTheGuideTheDrawerAndTheBoardItIsNotSeen() async throws {
        let covers: [(WindowModel, Bool) -> Void] = [
            { $0.showSettings = $1 }, { $0.drawerUp = $1 }, { $0.boardShown = $1 }, { $0.guide = $1 ? .welcome : nil },
        ]
        for (n, cover) in covers.enumerated() {
            let r = try rig(), (_, display, word) = try await drawn(r)
            cover(r.w, true)
            display.show()
            await pause()
            XCTAssertEqual(word.told, 0, "\(n)")
            cover(r.w, false)
            r.w.launchLive.look()
            XCTAssertEqual(word.told, 1, "\(n)")
        }
    }

    private func appLock(_ answer: AppLock.Answer) -> AppLock {
        AppLock(on: true, parts: .init(isActive: { true }, check: { _ in answer }, cancel: {}, method: { .faceID }))
    }

    func testUnderTheAppsCoverItSaysNothing() async throws {
        let lock = appLock(.refused), r = try rig(lock: lock), host = try await pane(r), word = Word(r.w)
        XCTAssertTrue(lock.hides)
        await isCurrent(host)
        await pause()
        XCTAssertEqual(word.told, 0)
        XCTAssertFalse(r.w.launchLive.isWaiting)
    }

    /// Unlocked before anybody asked.
    func testALaunchThatStartedLockedTakesItsTimeAlsoOnceUnlocked() async throws {
        let lock = appLock(.passed), r = try rig(lock: lock)
        lock.becameActive()
        await wait("the app unlocked") { !lock.hides }
        XCTAssertFalse(r.w.launchLive.isWaiting)
        let host = try await pane(r)
        await isCurrent(host)
        await pause()
        XCTAssertEqual(Word(r.w).told, 0)
    }

    func testNothingIsSaidOnceTheSplashHasGone() async throws {
        let r = try rig(), (_, display, word) = try await drawn(r)
        r.w.launchLive.end()
        display.show()
        await pause()
        XCTAssertEqual(word.told, 0)
    }

    // MARK: Under the splash

    private final class Sink: TerminalEngineDelegate {
        var sent = 0
        func engineGridChanged(cols: Int, rows: Int) {}
        func engineSend(_ bytes: [UInt8]) { sent += 1 }
    }

    /// Typed blind, and not kept either.
    func testUnderTheSplashAPaneTakesNoKeyAndItsProgramNoFocus() async throws {
        let r = try rig()
        r.w.underSplash = true
        let host = try await pane(r)
        host.term.feed(text: "\u{1b}[?1004h")
        host.term.core.sync()
        host.isActive = true
        host.appActiveChanged(true)
        await isCurrent(host)
        await pause()
        XCTAssertFalse(host.term.programFocus.front)
        XCTAssertEqual(host.keyBar.alpha, 0)
        // What the pane would send. The stream takes nothing here, with no connection.
        let sink = Sink()
        host.term.engineDelegate = sink
        host.term.insertText("a")
        host.term.deleteBackward()
        XCTAssertFalse(host.term.hardwareKeyDown(usage: 0x52, flags: [], characters: "", charactersIgnoringModifiers: ""))
        XCTAssertFalse(host.term.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
        XCTAssertEqual(sink.sent, 0)

        r.w.underSplash = false
        XCTAssertTrue(host.term.programFocus.front, "as on coming to the front")
        XCTAssertEqual(host.keyBar.alpha, 1)
        sink.sent = 0
        host.term.insertText("a")
        XCTAssertEqual(sink.sent, 1, "the new key alone, and none from before")
    }

    /// Once for all of them, as the person begins to see the pane.
    func testKeysTypedUnderTheSplashAreSaidToBeLostOnce() async throws {
        let r = try rig()
        r.w.underSplash = true
        let host = try await pane(r)
        Notice.shared.show("before")
        let press = try XCTUnwrap(KeyInput.press(typing: "a", mods: []))
        host.lostUnderSplash(press)
        host.lostUnderSplash(press)
        host.term.insertText("b")
        XCTAssertEqual(Notice.shared.message, "before", "nobody would see it yet")
        r.w.underSplash = false
        XCTAssertEqual(Notice.shared.message, Messages.stillReconnecting)
        Notice.shared.show("after")
        r.w.underSplash = true
        r.w.underSplash = false
        XCTAssertEqual(Notice.shared.message, "after")
    }

    /// A modifier alone, a shortcut, and no key at all.
    func testWhatTypesNothingUnderTheSplashSaysNothing() async throws {
        let r = try rig()
        r.w.underSplash = true
        let host = try await pane(r)
        Notice.shared.show("before")
        host.lostUnderSplash(.init(usage: UIKeyboardHIDUsage.keyboardLeftShift.rawValue, flags: .shift, characters: "", charactersIgnoringModifiers: ""))
        host.lostUnderSplash(try XCTUnwrap(KeyInput.press(typing: "w", mods: .cmd)))
        r.w.underSplash = false
        XCTAssertEqual(Notice.shared.message, "before")
    }

    /// The text system's other ways in: a replacement, an input method, the space bar's drag. What was begun there
    /// doesn't go on once the person sees the pane either.
    func testNoOtherWayOfTypingGetsPastTheSplash() async throws {
        let none = GhosttyTextRange(NSRange(location: 0, length: 0))
        let ways: [(name: String, under: (GhosttyTerminalView) -> Void, after: (GhosttyTerminalView) -> Void)] = [
            ("a replacement", { $0.replace(none, withText: "ls") }, { _ in }),
            ("an input method", { $0.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0)) }, { $0.unmarkText() }),
            ("the space bar", {
                $0.beginFloatingCursor(at: .zero)
                $0.updateFloatingCursor(at: CGPoint(x: 20, y: 0))
            }, { $0.updateFloatingCursor(at: CGPoint(x: 60, y: 0)) }),
        ]
        for way in ways {
            let r = try rig()
            r.w.underSplash = true
            let host = try await pane(r), sink = Sink()
            host.term.engineDelegate = sink
            Notice.shared.show("before")
            way.under(host.term)
            XCTAssertEqual(sink.sent, 0, way.name)
            XCTAssertEqual(Notice.shared.message, "before", way.name)
            r.w.underSplash = false
            XCTAssertEqual(Notice.shared.message, Messages.stillReconnecting, way.name)
            way.after(host.term)
            XCTAssertEqual(sink.sent, 0, way.name)
            XCTAssertFalse(host.term.hasText, way.name)
            host.term.insertText("a")
            XCTAssertEqual(sink.sent, 1, way.name)
        }
    }

    /// The system repeats it, as text, for as long as it is down.
    func testAKeyHeldWhileTheSplashOpensTypesNothing() async throws {
        let r = try rig()
        r.w.underSplash = true
        let host = try await pane(r), sink = Sink()
        host.term.engineDelegate = sink
        host.term.inputState.keyDown = { 4 }
        host.term.inputState.heldOver = KeyRepeater(clock: ManualKeyRepeatClock(), keyIsDown: { _ in true })
        XCTAssertTrue(host.term.becomeFirstResponder())
        r.w.underSplash = false
        host.term.insertText("a")
        XCTAssertEqual(sink.sent, 0)
        host.term.hardwareKeyUp(usage: 4)
        host.term.insertText("a")
        XCTAssertEqual(sink.sent, 1)
        _ = host.term.resignFirstResponder()
    }

    /// The pane that was typed in belongs to another window by the time this one's splash opens: the word is this one's.
    func testTheLostKeysAreTheWindowsNotThePanes() async throws {
        let ways: [(name: String, type: (GhosttyTerminalView) -> Void)] = [
            ("a key", { $0.insertText("a") }),
            ("an input method", { $0.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0)) }),
        ]
        for way in ways {
            let r = try rig()
            r.w.underSplash = true
            let host = try await pane(r), other = WindowPanes()
            Notice.shared.show("before")
            way.type(host.term)
            other.take(host, key: .init(server: r.server.id, session: "work", block: "bw1"))
            XCTAssertFalse(host.term.hasText, way.name)
            XCTAssertEqual(Notice.shared.message, "before", "\(way.name): the splash is still there")
            r.w.underSplash = false
            XCTAssertEqual(Notice.shared.message, Messages.stillReconnecting, way.name)
        }
    }

    func testKeysLostInTwoPanesAreSaidOnce() async throws {
        let r = try rig(blocks: ["bw1", "b2"])
        r.w.underSplash = true
        let one = try await pane(r), two = try await pane(r, "b2")
        one.term.insertText("a")
        two.term.insertText("b")
        func shown() throws -> Int { try XCTUnwrap(Mirror(reflecting: Notice.shared.lastPlain).children.first?.value as? Int) }
        let before = try shown()
        r.w.underSplash = false
        XCTAssertEqual(try shown(), before + 1)
    }

    /// A window that can have the keyboard, with a pane that is the active one.
    private func typedIn(_ r: Rig, hardware: Bool) async throws -> TerminalHost {
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        r.w.underSplash = true
        let host = try await pane(r)
        host.hardwareKeyboard = { hardware }
        host.appInFront = { true }
        host.composeSlot = r.app.compose.slots.slot(for: .init(server: r.server.id, session: "work", block: "bw1"))
        host.isActive = true
        return host
    }

    private func composeGetsTheKeyboard(_ r: Rig, _ host: TerminalHost) async throws {
        let trace = KeyboardTrace()
        defer { trace.stop() }
        trace.follow(host)
        r.w.underSplash = false
        try await wait("Compose's keyboard", after: trace.giveBack) { host.composeHoldsKeyboard }
        host.closeCompose()
        _ = host.term.resignFirstResponder()
    }

    /// A tapped notification of a reply that was kept opens it.
    func testComposeThatIsAskedForUnderTheSplashTakesTheKeyboardAsItOpens() async throws {
        let r = try rig(), host = try await typedIn(r, hardware: false)
        r.app.compose.open(.init(server: r.server.id, session: "work", block: "bw1"))
        await pause()
        XCTAssertTrue(host.composeSlot.open)
        XCTAssertFalse(host.term.isFirstResponder || host.composeHoldsKeyboard)
        try await composeGetsTheKeyboard(r, host)
    }

    /// The pane has the keyboard under the splash, and Compose's draft is open.
    func testAnOpenDraftTakesNoHardwareKeyUnderTheSplash() async throws {
        let r = try rig()
        r.app.compose.slots.slot(for: .init(server: r.server.id, session: "work", block: "bw1")).open = true
        let host = try await typedIn(r, hardware: true)
        await wait("the pane's keyboard") { host.term.isFirstResponder && host.keyBar.window != nil }
        await pause()
        XCTAssertFalse(host.composeHoldsKeyboard)
        try await composeGetsTheKeyboard(r, host)
    }

    /// The bar takes rows: were the keyboard taken only as the splash opens, the pane would be resized on the
    /// computer then.
    func testTheKeyboardIsNotWhatTheOpeningChanges() async throws {
        let r = try rig()
        r.w.underSplash = true
        let host = try await pane(r)
        host.hardwareKeyboard = { true }
        XCTAssertTrue(host.term.becomeFirstResponder())
        host.layoutIfNeeded()
        let size = host.term.frame.size
        r.w.underSplash = false
        await pause()
        host.layoutIfNeeded()
        XCTAssertTrue(host.term.isFirstResponder)
        XCTAssertEqual(host.term.frame.size, size)
        _ = host.term.resignFirstResponder()
    }

    /// Two windows, one under its splash: the key is the one's that has the keyboard, whichever was in use before.
    func testAShortcutAsksTheWindowThatHasTheKeyboard() async throws {
        let scene = try XCTUnwrap(window.windowScene?.session.persistentIdentifier)
        // Only the key window's responder is asked for.
        window.makeKeyAndVisible()
        for coveredHasKeyboard in [true, false] {
            let r = try rig(), one = r.w, host = try await pane(r)
            one.sceneID = coveredHasKeyboard ? scene : "scene-1"
            let two = second(r, scene: coveredHasKeyboard ? "scene-2" : scene)
            XCTAssertTrue(host.term.becomeFirstResponder())
            one.underSplash = true
            (coveredHasKeyboard ? two : one).used()
            XCTAssertTrue(r.app.front === (coveredHasKeyboard ? two : one))
            AppShortcutCommands.run(.closeTab, r.app)
            XCTAssertNil(one.lastCommand)
            XCTAssertEqual(two.lastCommand?.command, coveredHasKeyboard ? nil : .closeTab)
            one.underSplash = false
            _ = host.term.resignFirstResponder()
            r.app.windowList.sceneGone(two)
        }
    }

    /// The Mac's shortcuts go by the menus, not by the pane.
    func testUnderTheSplashNoShortcutOfTheAppRuns() throws {
        let r = try rig()
        r.w.underSplash = true
        AppShortcutCommands.run(.closeTab, r.app)
        XCTAssertNil(r.w.lastCommand)
        r.w.underSplash = false
        AppShortcutCommands.run(.closeTab, r.app)
        XCTAssertEqual(r.w.lastCommand?.command, .closeTab)
    }
}
