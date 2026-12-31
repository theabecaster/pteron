import RexKit
import XCTest
@testable import Pteron
@testable import RexKit

/// When a pane shows the early picture, where it lies, and everything that ends it
/// (TerminalHost+EarlyPicture.swift). The maker is the test's own.
@MainActor
final class EarlyPictureHostTests: XCTestCase {
    private var window: UIWindow!
    private var panes = PaneBaseline()

    override func setUp() async throws {
        panes = PaneBaseline()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 600))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.isHidden = false
    }

    override func tearDown() async throws {
        for v in window.subviews {
            (v as? TerminalHost)?.stop()
            v.removeFromSuperview()
        }
        window.isHidden = true
        window = nil
        let gone = await panes.cleared()
        XCTAssertTrue(gone, "LEAKCHECK \(name): \(panes.left) panes left")
    }

    @MainActor
    private final class Maker {
        var asked: [(request: SnapshotPicture.Request, job: SnapshotPicture.Job, done: @MainActor (SnapshotPicture.Picture?) -> Void)] = []
        func answer(_ size: CGSize = CGSize(width: 360, height: 300), cursorRow: Int = 3) {
            asked.last?.done(SnapshotPicture.Picture(image: UIImage(), size: size, cursorRow: cursorRow, rowHeight: 15))
        }
    }

    private struct Pane {
        let host: TerminalHost
        let stream: TerminalStream
        let maker: Maker
        /// Cut at READY.
        let snapshot: [UInt8]
        let rest: [UInt8]
    }

    private static let welcome: [UInt8] = [0x81] + [UInt8](repeating: 0xAB, count: 16) + [0, 0, 0] + [0x60, 0xEA, 0, 0] + [7, 0, 0, 0, 0, 0, 0, 0]

    private func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    /// A pane on screen whose stream is live and whose snapshot has not come. `old`: it shows a
    /// screen from before.
    private func pane(old: Bool = false, delay: TimeInterval = 0.02) async throws -> Pane {
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let stream = TerminalStream(control: control, sessionID: "s", blockID: "b")
        let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        let maker = Maker()
        host.voiceOver = { false }
        host.hardwareKeyboard = { false }
        host.early.delay = delay
        host.early.chipDelay = 0.05
        host.early.make = { maker.asked.append(($0, $1, $2)) }
        host.frame = CGRect(x: 0, y: 0, width: 360, height: 500)
        window.addSubview(host)
        host.layoutIfNeeded()
        let started = await eventually { stream.gen > 0 && stream.isFenced }
        XCTAssertTrue(started)
        let source = GhosttyCore(cols: 40, rows: 10)
        source.feed(Array(((0..<2000).map { "line \($0)\r\n" }.joined() + "$ ").utf8))
        source.sync()
        let cut = try cutAtReady(try XCTUnwrap(source.encodeSnapshot()))
        let p = Pane(host: host, stream: stream, maker: maker, snapshot: cut.ready, rest: cut.rest)
        try stream.acceptWelcome(Self.welcome, gen: stream.gen, fresh: true, collectSnapshot: true)
        if old {
            begin(p)
            await finish(p)
            XCTAssertTrue(host.hasScreen)
            stream.fence.raise(exact: true)
        }
        return p
    }

    /// The snapshot up to READY.
    private func begin(_ p: Pane) {
        _ = p.host.streamGhosttySnapshot(.begin)
        p.snapshot.withUnsafeBufferPointer { _ = p.host.streamGhosttySnapshot(.bytes($0)) }
        _ = p.host.streamGhosttySnapshot(.ready)
    }

    /// The history, and the snapshot's end.
    private func end(_ p: Pane) {
        p.rest.withUnsafeBufferPointer { _ = p.host.streamGhosttySnapshot(.bytes($0)) }
        XCTAssertTrue(p.host.streamGhosttySnapshot(.end(complete: true)))
    }

    /// The snapshot's end, and the fence down.
    private func finish(_ p: Pane) async {
        end(p)
        let parsed = await eventually { p.host.hasScreen }
        XCTAssertTrue(parsed)
        p.stream.fence.arrived()
        let down = await eventually { !p.stream.isFenced }
        XCTAssertTrue(down)
    }

    /// A pane that shows a picture.
    private func covered(old: Bool = false) async throws -> Pane {
        let p = try await pane(old: old)
        begin(p)
        let asked = await eventually { p.maker.asked.count == 1 }
        XCTAssertTrue(asked)
        p.maker.answer()
        XCTAssertNotNil(p.host.early.view)
        return p
    }

    // MARK: When

    func testASlowSnapshotShowsItsScreenUntilTheLiveOneIsThere() async throws {
        let p = try await covered()
        XCTAssertEqual(p.maker.asked[0].request.bytes, p.snapshot, "the bytes through READY")
        XCTAssertEqual(p.host.early.view?.frame, p.host.bounds, "opaque over the whole pane")
        XCTAssertTrue(p.host.early.view?.isOpaque == true)
        end(p)
        let parsed = await eventually { p.host.hasScreen }
        XCTAssertTrue(parsed)
        XCTAssertNotNil(p.host.early.view, "it stays while the fence is up")
        var atTheFall: Bool?
        p.stream.whenCurrent { atTheFall = p.host.early.view == nil }
        p.stream.fence.arrived()
        let down = await eventually { !p.stream.isFenced }
        XCTAssertTrue(down)
        XCTAssertEqual(atTheFall, true, "gone before the fence releases anything")
        await pause(0.15)
        XCTAssertNil(p.host.statusChipText)
    }

    func testAFastSnapshotMakesNone() async throws {
        let p = try await pane(delay: 0.3)
        begin(p)
        await finish(p)
        XCTAssertNil(p.host.early.work)
        await pause(0.4)
        XCTAssertEqual(p.maker.asked.count, 0)
    }

    func testAFastLinkWithALongSnapshotMakesNoneUntilItSlowsDown() async throws {
        let p = try await pane(delay: 0.3)
        begin(p)
        for _ in 0..<12 {
            [UInt8](repeating: 0, count: 300 << 10).withUnsafeBufferPointer { _ = p.host.streamGhosttySnapshot(.bytes($0)) }
            await pause(0.08)
            XCTAssertEqual(p.maker.asked.count, 0)
        }
        let asked = await eventually { p.maker.asked.count == 1 }
        XCTAssertTrue(asked)
        XCTAssertEqual(p.maker.asked.last?.request.bytes, p.snapshot, "still the bytes through READY")
        XCTAssertNil(p.host.early.work, "one try")
    }

    /// The history of an agent's transcript at the pace of 3G, about 460 KB a second once unpacked, and
    /// on a good link.
    func testAtThePaceOf3GThePictureComesAndOnAGoodLinkNone() async throws {
        for (every, makes) in [(0.14, true), (0.01, false)] {
            let p = try await pane(delay: EarlyPicture.delay)
            begin(p)
            let end = CACurrentMediaTime() + 1
            while CACurrentMediaTime() < end {
                await pause(every)
                [UInt8](repeating: 0, count: 64 << 10).withUnsafeBufferPointer { _ = p.host.streamGhosttySnapshot(.bytes($0)) }
            }
            XCTAssertEqual(p.maker.asked.count, makes ? 1 : 0)
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    /// Bytes that came while the main thread was busy have not been counted yet.
    func testALookThatComesLateMakesNone() async throws {
        let p = try await pane(delay: 0.3)
        begin(p)
        block(0.5)
        await pause(0.05)
        XCTAssertEqual(p.maker.asked.count, 0)
        XCTAssertNotNil(p.host.early.work, "it looks again")
        await finish(p)
        await pause(0.4)
        XCTAssertEqual(p.maker.asked.count, 0)
    }

    private func block(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    func testNoneForAReaderOrVoiceOverOrACoveredPane() async throws {
        let setups: [(String, @MainActor (TerminalHost) -> Void)] = [
            ("VoiceOver", { $0.voiceOver = { true } }), ("board", { $0.setCovered(true) }), ("locked", { $0.setLocked(true) }),
            ("find", { $0.openFind(text: "x", focus: false) }), ("selecting", { $0.selecting = true }),
        ]
        for (name, setup) in setups {
            let p = try await pane(old: true)
            setup(p.host)
            begin(p)
            await pause(0.15)
            XCTAssertEqual(p.maker.asked.count, 0, name)
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    /// Refused before any question, with the words typing gets there; and no upload may end in it.
    func testNothingIsAskedOrSentOverAPicture() async throws {
        let p = try await covered(), host = p.host
        defer { Notice.shared.dismiss() }
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "EarlyPictureHostTests-\(UUID().uuidString)")))
        let app = AppModel(prefs: prefs, connect: false)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "http://127.0.0.1:1"), prefs: prefs,
                                      notifier: app.notifier, deviceID: "a1b2c3d4")
        let files = PaneFiles(server: server, sessionID: "s", blockID: "b")
        host.files = files
        host.inputStamp = { [stream = p.stream] in
            var stamp = stream.inputStamp
            stamp.connected = true
            return stamp
        }
        var asked = 0, written = 0
        host.confirmPaste = { _, _ in asked += 1 }
        host.composeWrite = { _, _, _, _ in written += 1 }
        let field = host.keyBar.compose.field
        for text in ["one\ntwo", "one"] {
            field.text = text
            host.keyBar.compose.textViewDidChange(field)
            let sends: [@MainActor () -> Void] = [{ host.sendCompose() }, { host.paste(text) }, { host.insertPath(text) }]
            for send in sends {
                Notice.shared.dismiss()
                send()
                XCTAssertEqual(Notice.shared.message, Messages.stillReconnecting)
            }
            XCTAssertEqual(host.composeSlot.text, text)
        }
        XCTAssertEqual([asked, written], [0, 0])
        XCTAssertFalse(host.underSaved)
        XCTAssertTrue(files.isBehind(), "a file sent now would be typed by the computer")
        host.dropPicture()
        XCTAssertTrue(p.stream.isFenced)
        XCTAssertFalse(files.isBehind(), "the fence alone ends no upload")
        await finish(p)
        host.paste("one\ntwo")
        XCTAssertEqual(asked, 1)
        withExtendedLifetime(app) {}
    }

    // MARK: Under the tab's saved text

    /// `p` is the pane of a tab whose saved text shows over it. The window holds its `panes` weakly, so the
    /// test keeps them to its end.
    private func underSavedText(_ p: Pane) throws -> (app: AppModel, server: ServerConnection, saved: SavedTab, panes: WindowPanes) {
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "EarlyPictureHostTests-\(UUID().uuidString)")))
        let app = AppModel(prefs: prefs, connect: false)
        let s = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                 prefs: prefs, notifier: app.notifier, deviceID: "a1b2c3d4")
        app.servers.append(s)
        s.sessions = [SessionEntry(id: "work", label: "work")]
        s.views["work"] = CloseNextTests.view("work", ["w1", "w2"])
        s.phase = .online
        s.synced = true
        app.front.select(s, session: "work", window: "w1")
        let panes = WindowPanes()
        app.front.panes = panes
        let key = TerminalHostPool.Key(server: s.id, session: "work", block: "bw1")
        app.pool.add(p.host, for: key)
        panes.take(p.host, key: key)
        let saved = SavedTab(selection: Selection(serverID: s.id, sessionID: "work", windowID: "w1"), address: s.config.url, active: "bw1",
                             title: "zsh", canvas: .zero, reach: 0, look: .init(font: "", size: 12), date: Date(),
                             panes: [.init(block: "bw1", rect: nil, text: "old", cols: 40, rows: 10)])
        app.front.saved = .init(tab: saved)
        XCTAssertTrue(p.host.underSaved)
        return (app, s, saved, panes)
    }

    func testTheSavedTextGoesForThePictureAndDoesNotComeBack() async throws {
        for (old, dropped) in [(false, false), (false, true), (true, false), (true, true)] {
            let p = try await pane(old: old), t = try underSavedText(p), window = t.app.front
            defer { withExtendedLifetime(t.panes) {} }
            p.host.inputStamp = { [stream = p.stream] in
                var stamp = stream.inputStamp
                stamp.connected = true
                return stamp
            }
            let before = p.host.stampNow()
            begin(p)
            let asked = await eventually { p.maker.asked.count == 1 }
            XCTAssertTrue(asked)
            XCTAssertNotNil(window.saved, "not before there is a picture")
            p.maker.answer()
            XCTAssertEqual(p.host.early.view?.frame, p.host.bounds)
            let gone = await eventually { window.saved == nil }
            XCTAssertTrue(gone)
            XCTAssertTrue(p.host.showsPicture && !p.host.locked)
            p.stream.send(text: "x\r")
            XCTAssertEqual(p.stream.fence.heldCount, 0)
            XCTAssertNotNil(p.host.changed(since: before))
            XCTAssertNotNil(p.host.changed(since: p.host.stampNow()))
            if dropped {
                p.host.streamStatus(.reconnecting)
                XCTAssertFalse(p.host.showsPicture)
                XCTAssertEqual(p.host.hasScreen, old)
                XCTAssertEqual(p.host.subviews.contains { $0 is GlideLoader }, !old, "never an empty pane")
            } else {
                await finish(p)
                XCTAssertFalse(p.host.showsPicture)
            }
            window.savedTabs.look()
            await pause(0.05)
            XCTAssertNil(window.saved)
            XCTAssertFalse(window.savedTabs.card)
            p.host.evict()
            p.host.removeFromSuperview()
        }
    }

    /// The pane has no screen of its own yet: the text is all there is to read, unless another tab was
    /// shown since.
    func testTheSavedTextIsBackWhenTheComputerGoesAfterThePicture() async throws {
        for moved in [false, true] {
            let p = try await pane(), t = try underSavedText(p), window = t.app.front
            defer { withExtendedLifetime(t.panes) {} }
            begin(p)
            let asked = await eventually { p.maker.asked.count == 1 }
            XCTAssertTrue(asked)
            p.maker.answer()
            let gone = await eventually { window.saved == nil }
            XCTAssertTrue(gone)
            p.host.streamStatus(.reconnecting)
            window.savedTabs.look()
            XCTAssertNil(window.saved, "only reconnecting: the loader")
            if moved {
                for tab in ["w2", "w1"] {
                    window.selection = Selection(serverID: t.server.id, sessionID: "work", windowID: tab)
                    window.savedTabs.look()
                }
            }
            t.server.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
            window.savedTabs.look()
            if moved {
                let card = await eventually { window.savedTabs.card }
                XCTAssertTrue(card)
                XCTAssertNil(window.saved)
            } else {
                // Nor does a read of the empty pane come over it.
                await pause(0.1)
                XCTAssertEqual(window.saved?.tab, t.saved)
                XCTAssertTrue(p.host.locked && !window.savedTabs.card)
                guard case .saved(t.saved) = window.savedTabs.leaving() else { return XCTFail("the file keeps it too") }
                t.server.phase = .online
                window.savedTabs.look()
                XCTAssertNotNil(window.saved, "until there is something to go for")
            }
            p.host.evict()
            p.host.removeFromSuperview()
        }
    }

    func testTheSavedTextStaysWithoutAPictureItCanGoFor() async throws {
        // Gone again before anyone looked.
        let p = try await pane(), t = try underSavedText(p)
        defer { withExtendedLifetime(t.panes) {} }
        begin(p)
        let asked = await eventually { p.maker.asked.count == 1 }
        XCTAssertTrue(asked)
        p.maker.answer()
        p.host.dropPicture()
        await pause(0.05)
        XCTAssertNotNil(t.app.front.saved)
        p.host.evict()
        p.host.removeFromSuperview()

        // The computer is out of reach while the pane's own data goes on; then it is back.
        let q = try await pane(), u = try underSavedText(q)
        u.server.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        begin(q)
        let made = await eventually { q.maker.asked.count == 1 }
        XCTAssertTrue(made)
        q.maker.answer()
        await pause(0.05)
        XCTAssertNotNil(u.app.front.saved)
        u.server.phase = .online
        u.app.front.savedTabs.look()
        XCTAssertNil(u.app.front.saved, "in the same turn")
        XCTAssertTrue(q.host.showsPicture)

        // A launch's text that is read only now comes over no picture.
        u.app.prefs.lastSelection = u.saved.selection
        XCTAssertEqual(u.app.launchTab(for: u.app.front).last, u.saved.selection)
        u.app.front.savedTabs.offer(u.saved)
        u.app.front.savedTabs.splashOpens()
        XCTAssertNil(u.app.front.saved)
        q.host.evict()
        q.host.removeFromSuperview()

        // The app's lock over it.
        let r = try await pane(), v = try underSavedText(r)
        r.host.setLocked(true)
        begin(r)
        await pause(0.15)
        XCTAssertEqual(r.maker.asked.count, 0)
        XCTAssertNotNil(v.app.front.saved)
        r.host.evict()
    }

    // MARK: Its end

    private var enders: [(String, @MainActor (TerminalHost) -> Void)] {
        [
            ("begin", { _ = $0.streamGhosttySnapshot(.begin) }),
            ("cut short", { _ = $0.streamGhosttySnapshot(.end(complete: false)) }),
            ("reset", { $0.streamReset(cols: 80, rows: 24) }),
            ("dropped", { $0.streamStatus(.reconnecting) }),
            ("closed", { $0.streamStatus(.ended("gone")) }),
            ("park", { $0.park() }),
            ("warm", { $0.warm() }),
            ("stop", { $0.stop() }),
            ("board", { $0.setCovered(true) }),
            ("window away", { $0.setWindowAway(true) }),
            ("theme", { $0.applyTheme($0.theme) }),
            ("text size", { $0.setFontSize($0.fontSize + 1) }),
            ("width", { $0.frame.size.width = 300; $0.layoutIfNeeded() }),
            ("fence", { $0.streamFence(false, screen: false) }),
        ]
    }

    func testEverythingThatEndsAPicture() async throws {
        for (name, end) in enders {
            let p = try await covered()
            end(p.host)
            XCTAssertNil(p.host.early.view, name)
            XCTAssertFalse(p.host.subviews.contains { $0 is EarlyPictureView }, name)
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    func testARestoreThatFailsEndsIt() async throws {
        let p = try await covered()
        // It begins as a snapshot, so it is taken, and its decoding fails.
        let broken = [UInt8](repeating: 0xff, count: 64)
        p.host.snapshot.reset()
        (Array(p.snapshot.prefix(40)) + broken).withUnsafeBufferPointer { _ = p.host.streamGhosttySnapshot(.bytes($0)) }
        XCTAssertTrue(p.host.streamGhosttySnapshot(.end(complete: true)))
        let gone = await eventually { p.host.early.view == nil }
        XCTAssertTrue(gone)
        XCTAssertFalse(p.host.hasScreen)
    }

    func testAPictureOnItsWayNeverShowsAfterAnyOfThem() async throws {
        for (name, end) in enders where name != "width" {
            let p = try await pane()
            begin(p)
            let asked = await eventually { p.maker.asked.count == 1 }
            XCTAssertTrue(asked, name)
            end(p.host)
            XCTAssertTrue(p.maker.asked[0].job.isCancelled, "\(name): no GPU work after this")
            p.maker.answer()
            XCTAssertNil(p.host.early.view, name)
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    func testAPictureForAnotherWidthOrForAPaneNowReadIsNotShown() async throws {
        for change in [{ $0.frame.size.width = 300 }, { $0.openFind(text: "x", focus: false) }] as [@MainActor (TerminalHost) -> Void] {
            let p = try await pane(old: true)
            begin(p)
            let asked = await eventually { p.maker.asked.count == 1 }
            XCTAssertTrue(asked)
            change(p.host)
            p.maker.answer()
            XCTAssertNil(p.host.early.view)
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    // MARK: Input

    func testNothingTypedUnderItIsHeld() async throws {
        let p = try await covered(old: true)
        p.stream.send(text: "rm ")
        XCTAssertEqual(p.stream.fence.heldCount, 0)
        p.host.performFromPalette(.pageUp)
        XCTAssertNil(p.host.early.view)
        p.stream.send(text: "x\r")
        XCTAssertEqual(p.stream.fence.heldCount, 0, "nor after it went, behind the same fence")
    }

    /// A question that was open when the picture came, and one asked under it, answered at any time.
    func testNothingConfirmedAcrossItIsWritten() async throws {
        let p = try await pane(old: true)
        p.host.inputStamp = { [stream = p.stream] in
            var stamp = stream.inputStamp
            stamp.connected = true
            return stamp
        }
        let before = p.host.stampNow()
        XCTAssertNil(p.host.changed(since: before))
        begin(p)
        let asked = await eventually { p.maker.asked.count == 1 }
        XCTAssertTrue(asked)
        p.maker.answer()
        XCTAssertNotNil(p.host.early.view)
        XCTAssertNotNil(p.host.changed(since: before))
        XCTAssertNotNil(p.host.overtaken(before), "nor what waited behind the fence")
        let under = p.host.stampNow()
        XCTAssertNotNil(p.host.changed(since: under))
        await finish(p)
        XCTAssertNil(p.host.early.view)
        XCTAssertNotNil(p.host.changed(since: before))
        XCTAssertNotNil(p.host.changed(since: under))
        XCTAssertNil(p.host.changed(since: p.host.stampNow()))
    }

    func testAFingerDownOnThePaneMakesNone() async throws {
        let p = try await pane(old: true)
        let finger = UITouch()
        XCTAssertTrue(p.host.gestureRecognizer(p.host.tapGR, shouldReceive: finger))
        begin(p)
        await pause(0.15)
        XCTAssertEqual(p.maker.asked.count, 0)
        // Nor one that was on its way as the finger came down.
        let q = try await pane(old: true)
        begin(q)
        let asked = await eventually { q.maker.asked.count == 1 }
        XCTAssertTrue(asked)
        XCTAssertTrue(q.host.gestureRecognizer(q.host.tapGR, shouldReceive: finger))
        q.maker.answer()
        XCTAssertNil(q.host.early.view)
        withExtendedLifetime(finger) {}
    }

    func testAKeyHeldAcrossItCountsNoMore() async throws {
        let p = try await covered(old: true)
        let term = p.host.term
        XCTAssertTrue(term.hardwareKeyDown(usage: UIKeyboardHIDUsage.keyboardUpArrow.rawValue, flags: [], characters: "",
                                           charactersIgnoringModifiers: UIKeyCommand.inputUpArrow))
        XCTAssertFalse(term.inputState.down.isEmpty)
        p.host.dropPicture()
        XCTAssertTrue(term.inputState.down.isEmpty, "no release without its press")
        // The key bar's: a tap whose finger was down as the picture came or went.
        let cap = KeyCap(key: "enter", kind: .normal)
        var fired = 0
        cap.onFire = { fired += 1 }
        cap.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        let finger = UITouch()
        _ = cap.beginTracking(finger, with: nil)
        cap.endTracking(finger, with: nil)
        XCTAssertEqual(fired, 1)
        _ = cap.beginTracking(finger, with: nil)
        cap.letGo()
        cap.endTracking(finger, with: nil)
        XCTAssertEqual(fired, 1)
    }

    func testNoTouchReachesThePaneUnderIt() async throws {
        let p = try await covered(old: true)
        let tap = UITapGestureRecognizer()
        XCTAssertFalse(p.host.gestureRecognizer(tap, shouldReceive: UITouch()))
        XCTAssertTrue(p.host.hitTest(CGPoint(x: 180, y: 450), with: nil) is EarlyPictureView, "beside a small picture too")
        p.host.dropPicture()
        XCTAssertTrue(p.host.gestureRecognizer(tap, shouldReceive: UITouch()))
    }

    func testATouchPicksThePaneAndUncoversOnlyAnOldScreen() async throws {
        for old in [true, false] {
            let p = try await covered(old: old)
            var focused = 0
            p.host.onFocus = { focused += 1 }
            p.host.early.view?.touchesEnded([], with: nil)
            XCTAssertEqual(focused, 1)
            XCTAssertEqual(p.host.early.view == nil, old)
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    func testFindCopySelectAllAndScrollKeysNeedAnOldScreen() async throws {
        let actions: [(String, @MainActor (TerminalHost) -> Void)] = [
            ("find", { $0.performFind(.open) }), ("find menu", { $0.findFromMenu() }),
            ("copy", { $0.performFromPalette(.copy) }), ("select all", { $0.performFromPalette(.selectAll) }),
            ("page", { $0.performFromPalette(.pageDown) }), ("prompt", { $0.performFromPalette(.promptPrevious) }),
            ("page key", { $0.unboundKeyDown(usage: .keyboardPageUp, flags: []) }),
        ]
        for old in [true, false] {
            for (name, act) in actions {
                let p = try await covered(old: old)
                act(p.host)
                XCTAssertEqual(p.host.early.view == nil, old, "\(name), old screen: \(old)")
                if !old { XCTAssertFalse(p.host.findOpen, name) }
                p.host.stop()
                p.host.removeFromSuperview()
            }
        }
    }

    // MARK: Compose

    private final class Finger: UITouch {
        var at = CGPoint(x: 100, y: 100)
        override func location(in view: UIView?) -> CGPoint { at }
    }

    /// A finger down and up on the picture, moved by `drag` between.
    private func touch(_ p: Pane, drag: CGFloat = 0) {
        let finger = Finger(), view = p.host.early.view
        view?.touchesBegan([finger], with: nil)
        if drag > 0 {
            finger.at.y += drag
            view?.touchesMoved([finger], with: nil)
        }
        view?.touchesEnded([finger], with: nil)
    }

    /// UIKit keeps the last responder until another takes the keyboard, and the pane with it.
    private func letGoOfTheKeyboard() {
        let scratch = UITextField()
        window.addSubview(scratch)
        scratch.becomeFirstResponder()
        scratch.resignFirstResponder()
        scratch.removeFromSuperview()
    }

    func testATapOnAPaneWithNoScreenYetBringsTheKeyboardAndKeepsThePicture() async throws {
        window.makeKeyAndVisible()
        for (old, active, drag, brings) in [(false, true, 0, true), (false, true, 40, false), (false, false, 0, false),
                                            (true, true, 0, false)] as [(Bool, Bool, CGFloat, Bool)] {
            let p = try await covered(old: old), name = "old \(old), active \(active), drag \(drag)"
            p.host.isActive = active
            var focused = 0
            p.host.onFocus = { focused += 1 }
            touch(p, drag: drag)
            XCTAssertEqual(focused, 1, name)
            XCTAssertEqual(p.host.hasKeyboard, brings, name)
            if brings { XCTAssertTrue(p.host.term.inputAccessoryView === p.host.keyBar, "with ✎ on it") }
            XCTAssertEqual(p.host.showsPicture, !old, name)
            p.stream.send(text: "x\r")
            XCTAssertEqual(p.stream.fence.heldCount, 0, "\(name): nothing typed there is kept")
            letGoOfTheKeyboard()
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    private func sendButton(_ p: Pane) throws -> UIButton {
        try XCTUnwrap(p.host.keyBar.compose.subviews.compactMap { $0 as? UIButton }.first { $0.accessibilityLabel == "Send" })
    }

    func testComposeStaysOpenOverTheSwapAndSendWaitsForTheLiveScreen() async throws {
        let p = try await covered(), host = p.host, field = host.keyBar.compose.field, send = try sendButton(p)
        var written = 0
        host.composeWrite = { _, _, _, _ in written += 1 }
        host.toggleCompose()
        field.text = "fix the tests"
        host.keyBar.compose.textViewDidChange(field)
        field.selectedRange = NSRange(location: 3, length: 0)
        func stays(_ when: String) {
            XCTAssertTrue(host.composeSlot.open && host.keyBar.composeOpen, when)
            XCTAssertEqual(field.text, "fix the tests", when)
            XCTAssertEqual(host.composeSlot.text, "fix the tests", when)
            XCTAssertEqual(field.selectedRange, NSRange(location: 3, length: 0), when)
            XCTAssertEqual(written, 0, "\(when): never sent by itself")
        }
        func waits(_ yes: Bool, _ when: String) {
            XCTAssertEqual(send.isEnabled, !yes, when)
            XCTAssertEqual(send.accessibilityTraits.contains(.notEnabled), yes, when)
            XCTAssertEqual(send.accessibilityValue, yes ? "Reconnecting…" : nil, when)
        }
        stays("over the picture")
        waits(true, "over the picture")
        Notice.shared.dismiss()
        field.onCommandReturn?()
        XCTAssertNil(Notice.shared.message, "⌘Return waits as ↑ does")

        end(p)
        let parsed = await eventually { host.hasScreen }
        XCTAssertTrue(parsed)
        waits(true, "the history is in, and the stream still catches up")
        p.stream.fence.arrived()
        let down = await eventually { !p.stream.isFenced }
        XCTAssertTrue(down)
        XCTAssertFalse(host.showsPicture)
        stays("live")
        waits(false, "live")

        let redraw = Array("\u{1b}[H\u{1b}[2Jall new".utf8)
        redraw.withUnsafeBufferPointer { host.streamFeed($0) }
        host.streamResized(cols: 60, rows: 20, owner: nil)
        host.layoutIfNeeded()
        await pause(0.05)
        stays("redrawn and resized")
        waits(false, "redrawn and resized")

        p.stream.fence.raise(exact: true)
        host.streamStatus(.reconnecting)
        stays("dropped")
        waits(true, "dropped")
        p.stream.fence.arrived()
        let back = await eventually { !p.stream.isFenced }
        XCTAssertTrue(back)
        stays("back")
        waits(false, "back")
        field.text = ""
        host.keyBar.compose.textViewDidChange(field)
        XCTAssertFalse(send.isEnabled, "nothing to send")
    }

    // MARK: Its place

    func testItsPlace() {
        func y(_ rows: Int, cursor: Int, height: CGFloat) -> CGFloat {
            EarlyPicture.origin(of: CGSize(width: 360, height: CGFloat(rows) * 5), cursorRow: cursor, rowHeight: 5, height: height).y
        }
        XCTAssertEqual(y(50, cursor: 49, height: 500), 0, "shorter than the pane: at the top")
        XCTAssertEqual(y(50, cursor: 49, height: 200), -50, "the keyboard is up: its last row at the bottom")
        XCTAssertEqual(y(50, cursor: 25, height: 200), -50)
        XCTAssertEqual(y(50, cursor: 0, height: 200), 0, "a cleared screen: the prompt stays in view")
        XCTAssertEqual(y(50, cursor: 4, height: 200), -20)
    }

    func testTheKeyboardAndASheetOnlyMoveIt() async throws {
        let p = try await pane()
        begin(p)
        let asked = await eventually { p.maker.asked.count == 1 }
        XCTAssertTrue(asked)
        p.maker.answer(CGSize(width: 360, height: 480), cursorRow: 31)
        let view = try XCTUnwrap(p.host.early.view)
        XCTAssertEqual(view.imageView.frame.minY, 0)
        p.host.frame.size.height = 300
        p.host.layoutIfNeeded()
        XCTAssertTrue(p.host.early.view === view)
        XCTAssertEqual(view.imageView.frame.maxY, 300, accuracy: 0.01)
        p.host.setSheetCover(100)
        XCTAssertEqual(view.imageView.frame.maxY, 200, accuracy: 0.01)
        XCTAssertEqual(view.frame, p.host.bounds)
    }

    // MARK: Its chip

    func testLoadingHistoryComesAfterAWhileAndGoesWithThePicture() async throws {
        let p = try await covered()
        XCTAssertNil(p.host.statusChipText)
        let said = await eventually { p.host.statusChipText == "Loading history…" }
        XCTAssertTrue(said)
        XCTAssertEqual(p.host.statusChipFrame.minY, 8, "at the top, not under the loader")
        p.host.dropPicture()
        XCTAssertNil(p.host.statusChipText)
    }

    func testAnotherChipStays() async throws {
        let p = try await pane(old: true)
        p.host.applyStatus("Resized elsewhere")
        begin(p)
        let asked = await eventually { p.maker.asked.count == 1 }
        XCTAssertTrue(asked)
        p.maker.answer()
        await pause(0.15)
        XCTAssertEqual(p.host.statusChipText, "Resized elsewhere")
        p.host.dropPicture()
        XCTAssertEqual(p.host.statusChipText, "Resized elsewhere")
    }

    func testAnOldScreenUncoveredBehindTheFenceSaysReconnecting() async throws {
        let p = try await covered(old: true)
        p.host.dropPicture()
        XCTAssertTrue(p.stream.isFenced)
        let said = await eventually { p.host.statusChipText == "Reconnecting…" }
        XCTAssertTrue(said)
    }

    // MARK: No old frame at the end

    /// A picture can come and go inside the time limit of the engine's hold.
    func testTheCatchUpHoldEndsUnderThePicture() async throws {
        let p = try await pane(old: true), core = p.host.term.core
        begin(p)
        let asked = await eventually { p.maker.asked.count == 1 }
        XCTAssertTrue(asked)
        XCTAssertTrue(core.isCatchUpHeld)
        p.maker.answer()
        XCTAssertNotNil(p.host.early.view)
        XCTAssertFalse(core.isCatchUpHeld, "the live screen is drawn under the picture before the picture goes")
        XCTAssertTrue(p.stream.isFenced, "and input still waits")
    }

    func testTheKeptFrameOfAnAppThatWasAwayEndsUnderThePicture() async throws {
        let p = try await pane(old: true)
        // As the app left with this screen on show, and came back to a stream that catches up.
        XCTAssertTrue(p.host.away.left(showing: (40, 10), hasScreen: true, inWindow: true))
        p.host.term.holdWhileAway()
        begin(p)
        let asked = await eventually { p.maker.asked.count == 1 }
        XCTAssertTrue(asked)
        p.maker.answer()
        XCTAssertFalse(p.host.term.awayHold, "the live screen is drawn under the picture before the picture goes")
    }
}
