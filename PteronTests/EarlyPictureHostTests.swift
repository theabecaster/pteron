import RexKit
import SwiftUI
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
        letGoOfTheKeyboard()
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

    /// The time as a test sets it, and the looks that are due.
    @MainActor
    private final class Clock {
        private(set) var now: TimeInterval = 100
        private var due: [(at: TimeInterval, work: DispatchWorkItem)] = []
        var looks: Int { due.count { !$0.work.isCancelled } }

        init(_ host: TerminalHost) {
            host.early.now = { self.now }
            host.early.later = { self.due.append((self.now + $0, $1)) }
        }

        func pass(_ seconds: TimeInterval) {
            let end = now + seconds
            while let next = due.indices.min(by: { due[$0].at < due[$1].at }), due[next].at <= end {
                let look = due.remove(at: next)
                now = look.at
                if !look.work.isCancelled { look.work.perform() }
            }
            now = end
        }
    }

    /// An active pane on screen whose stream is live and whose snapshot has not come, on a link that is
    /// `slow` (nil: nobody knows). `old`: it shows a screen from before.
    private func pane(old: Bool = false, slow: Bool? = true) async throws -> Pane {
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let stream = TerminalStream(control: control, sessionID: "s", blockID: "b")
        let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        let maker = Maker()
        host.voiceOver = { false }
        host.hardwareKeyboard = { false }
        host.isActive = true
        host.inputStamp = {
            var stamp = stream.inputStamp
            stamp.connected = true
            return stamp
        }
        // Nor has the stream a control connection here.
        host.isCurrent = { stream.isLive && !stream.isFenced }
        host.early.linkIsSlow = { false }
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
        host.early.linkIsSlow = { slow }
        return p
    }

    /// A pane as the app builds it asks its computer's connection, and one that is known to be slow has its picture
    /// at READY, with no look later.
    func testAPaneOnAComputerKnownToBeSlowHasItsPictureAtReady() async throws {
        let rig = try await ServerEventsTests.Rig(revision: 18)
        defer { rig.stop() }
        rig.fake.reply("data.connect", .none)
        let server = rig.server, control = rig.server.control, pool = TerminalHostPool()
        let view = PaneView(server: server, sessionID: "session:1", blockID: "block:1a", active: true, onFocus: {})
            .environment(rig.model).environment(rig.model.front).environment(rig.model.prefs).environment(pool)
        window.rootViewController = UIHostingController(rootView: view)
        func made() -> TerminalHost? { pool.host(for: .init(server: server.id, session: "session:1", block: "block:1a")) }
        await wait("the pane") { made()?.window != nil && made()?.isActive == true }
        let host = try XCTUnwrap(made()), stream = host.stream, maker = Maker()
        defer {
            window.rootViewController = nil
            host.evict()
        }
        XCTAssertNil(host.early.linkIsSlow(), "not connected")
        var looks = 0
        host.voiceOver = { false }
        host.early.make = { maker.asked.append(($0, $1, $2)) }
        host.early.later = { _, _ in looks += 1 }

        rig.on3G()
        server.start()
        await wait("the stream to ask for its ticket") { rig.fake.count("data.connect") >= 1 && stream.isFenced }
        let source = GhosttyCore(cols: 40, rows: 10)
        source.feed(Array("$ ".utf8))
        source.sync()
        let ready = try cutAtReady(try XCTUnwrap(source.encodeSnapshot())).ready
        try stream.acceptWelcome(Self.welcome, gen: stream.gen, fresh: true, collectSnapshot: true)
        _ = host.streamGhosttySnapshot(.begin)
        ready.withUnsafeBufferPointer { _ = host.streamGhosttySnapshot(.bytes($0)) }
        _ = host.streamGhosttySnapshot(.ready)
        XCTAssertEqual(maker.asked.count, 1)
        XCTAssertEqual(looks, 0)

        // A fast 5G: whether it carries the history fast too shows only as the history comes.
        control.tripForTesting = 0.02
        _ = try? await control.call("session.list")
        XCTAssertFalse(control.linkIsSlow)
        XCTAssertNil(host.early.linkIsSlow())
        rig.on3G(false)
        XCTAssertEqual(host.early.linkIsSlow(), false, "Wi-Fi")
    }

    /// The snapshot up to READY.
    private func begin(_ p: Pane) {
        _ = p.host.streamGhosttySnapshot(.begin)
        p.snapshot.withUnsafeBufferPointer { _ = p.host.streamGhosttySnapshot(.bytes($0)) }
        _ = p.host.streamGhosttySnapshot(.ready)
    }

    private func bytes(_ count: Int, to p: Pane) {
        [UInt8](repeating: 0, count: count).withUnsafeBufferPointer { _ = p.host.streamGhosttySnapshot(.bytes($0)) }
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
        XCTAssertEqual(p.maker.asked.count, 1)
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
        let falls = p.stream.fence.onDown
        p.stream.fence.onDown = { [weak host = p.host] shown in
            falls?(shown)
            atTheFall = host.map { $0.early.view == nil }
        }
        p.stream.fence.arrived()
        let down = await eventually { !p.stream.isFenced }
        XCTAssertTrue(down)
        XCTAssertEqual(atTheFall, true, "gone as the fence falls")
        await pause(0.15)
        XCTAssertNil(p.host.statusChipText)
    }

    func testALinkKnownToBeSlowNeedsNoLookAndAGoodOneGetsNone() async throws {
        for slow in [true, false] {
            let p = try await pane(slow: slow), clock = Clock(p.host)
            begin(p)
            XCTAssertEqual(p.maker.asked.count, slow ? 1 : 0, "in READY's own turn")
            XCTAssertEqual(clock.looks, 0)
            clock.pass(5)
            XCTAssertEqual(p.maker.asked.count, slow ? 1 : 0)
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    /// The link turns out to be fast while the picture is drawn: it shows only if the history is late after all.
    func testAPictureMadeForASlowLinkDoesNotShowOnceTheLinkIsFast() async throws {
        for known in [nil, false] as [Bool?] {
            let p = try await pane(slow: true), clock = Clock(p.host)
            begin(p)
            XCTAssertEqual(p.maker.asked.count, 1)
            p.host.early.linkIsSlow = { known }
            p.maker.answer()
            XCTAssertFalse(p.host.showsPicture)
            clock.pass(0.4)
            XCTAssertEqual(p.maker.asked.count, 1)
            clock.pass(1)
            XCTAssertEqual(p.maker.asked.count, known == nil ? 2 : 1, "nothing of the history came")
            if known == nil {
                p.maker.answer()
                XCTAssertTrue(p.host.showsPicture)
            }
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    /// A colored transcript on 3G, as measured: 393,216 bytes unpacked in the first second after READY,
    /// and the end 4.2 s later.
    func testAtTheMeasuredPaceOf3GThePictureComesWhereNobodyKnowsTheLink() async throws {
        let p = try await pane(slow: nil), clock = Clock(p.host)
        begin(p)
        for eighth in 1...8 {
            bytes(393_216 / 8, to: p)
            clock.pass(0.125)
            XCTAssertEqual(p.maker.asked.count, eighth < 4 ? 0 : 1, "half a second after READY")
        }
        XCTAssertEqual(p.maker.asked[0].request.bytes, p.snapshot, "the bytes through READY")
        p.maker.answer()
        XCTAssertTrue(p.host.showsPicture)
        clock.pass(4.2)
        XCTAssertEqual(p.maker.asked.count, 1, "one try")
    }

    func testASnapshotThatEndsBeforeTheLookMakesNone() async throws {
        let p = try await pane(slow: nil), clock = Clock(p.host)
        begin(p)
        XCTAssertEqual(clock.looks, 1)
        clock.pass(0.4)
        end(p)
        XCTAssertEqual(clock.looks, 0)
        clock.pass(5)
        XCTAssertEqual(p.maker.asked.count, 0)
    }

    /// What the pane reads off its own bytes: `first` of them by the first look, `seconds` after READY, then `each`
    /// by every one of `looks` more. When it says slow.
    private func slow(_ first: Int, in seconds: TimeInterval = 0.5, each: Int = 0, looks: Int = 0) -> TimeInterval? {
        var now = 10 + seconds, total = 1000 + first
        var pace = HistoryPace(at: 10, count: 1000)
        if pace.isSlow(at: now, total: total) { return now - 10 }
        for _ in 0..<looks {
            now += 0.25
            total += each
            if pace.isSlow(at: now, total: total) { return now - 10 }
        }
        return nil
    }

    func testThePacesThatAreSlow() {
        let kb = 1024
        XCTAssertEqual(HistoryPace(at: 10, count: 0).next, 10.5)
        XCTAssertEqual(slow(192 * kb), 0.5, "3G")
        XCTAssertEqual(slow(0), 0.5)
        XCTAssertNil(slow(384 * kb, each: 192 * kb, looks: 40), "four panes of a split that share a good link")
        XCTAssertNil(slow(2048 * kb, looks: 2), "a fast start, and a quiet moment after it")
        XCTAssertNotNil(slow(2048 * kb, looks: 40), "but not for ever")
        XCTAssertNil(slow(0, in: 0.875), "the main thread was busy: what came meanwhile is not counted yet")
        XCTAssertEqual(slow(0, in: 0.875, looks: 1), 1.125)
    }

    func testReadyTwiceIsOneTry() async throws {
        let p = try await covered()
        _ = p.host.streamGhosttySnapshot(.ready)
        XCTAssertEqual(p.maker.asked.count, 1)
        p.host.dropPicture()
        _ = p.host.streamGhosttySnapshot(.ready)
        XCTAssertEqual(p.maker.asked.count, 1)
        begin(p)
        XCTAssertEqual(p.maker.asked.count, 2, "another snapshot")
    }

    /// The panes of one app share its one picture.
    func testOnlyThePaneInUseHasOne() async throws {
        let turn = EarlyPictureTurn()
        let a = try await pane(), b = try await pane(), clock = Clock(b.host)
        for p in [a, b] { p.host.early.turn = turn }
        b.host.isActive = false
        begin(a)
        a.maker.answer()
        begin(b)
        clock.pass(1)
        XCTAssertEqual(b.maker.asked.count, 0, "not the active pane")
        XCTAssertTrue(a.host.showsPicture)

        a.host.isActive = false
        XCTAssertFalse(a.host.showsPicture, "it goes with the use, whatever the next pane has")
        b.host.setOtherWindowInUse(true)
        b.host.isActive = true
        clock.pass(1)
        XCTAssertEqual(b.maker.asked.count, 0, "nor in the window in use")
        b.host.setOtherWindowInUse(false)
        clock.pass(0)
        XCTAssertEqual(b.maker.asked.count, 1, "it gets one now")
        b.maker.answer()
        XCTAssertTrue(b.host.showsPicture)
        // Two that both take themselves for the one in use, for a moment.
        let c = try await pane()
        c.host.early.turn = turn
        begin(c)
        XCTAssertFalse(b.host.showsPicture)
        c.maker.answer()
        c.host.setOtherWindowInUse(true)
        XCTAssertFalse(c.host.showsPicture)
    }

    /// A look at a pane nobody sees doesn't count, and no timer waits for it: the look comes as the pane is
    /// seen, while its history still arrives.
    func testAPaneThatWasNotSeenHasItsLookOnceItIs() async throws {
        let ways: [(String, @MainActor (TerminalHost) -> Void, @MainActor (TerminalHost) -> Void)] = [
            ("locked", { $0.setLocked(true) }, { $0.setLocked(false) }), ("board", { $0.setCovered(true) }, { $0.setCovered(false) }),
            ("off screen", { $0.removeFromSuperview() }, { [window] in window?.addSubview($0) }),
            ("warm", { $0.warm(); $0.removeFromSuperview() }, { [window] in window?.addSubview($0) }),
        ]
        for (name, hide, show) in ways {
            for (slow, ended) in [(true, false), (nil, false), (true, true)] as [(Bool?, Bool)] {
                let p = try await pane(slow: slow), clock = Clock(p.host)
                hide(p.host)
                begin(p)
                clock.pass(5)
                XCTAssertEqual([p.maker.asked.count, clock.looks], [0, 0], name)
                if ended { end(p) }
                show(p.host)
                clock.pass(0)
                XCTAssertEqual(p.maker.asked.count, ended ? 0 : 1, "\(name): at once, the time it wasn't seen is no delay")
                if !ended {
                    p.maker.answer()
                    XCTAssertTrue(p.host.showsPicture, name)
                }
                p.host.stop()
                p.host.removeFromSuperview()
            }
        }
    }

    /// The first look comes no sooner for a pane that is seen before it is due, and none while it isn't.
    func testAPaneSeenRightAfterReadyWaitsForItsFirstLook() async throws {
        for ended in [true, false] {
            let p = try await pane(slow: nil), clock = Clock(p.host)
            p.host.setLocked(true)
            begin(p)
            clock.pass(0.02)
            p.host.setLocked(false)
            clock.pass(0.08)
            XCTAssertEqual([p.maker.asked.count, clock.looks], [0, 1])
            if ended {
                end(p)
                clock.pass(5)
                XCTAssertEqual(p.maker.asked.count, 0, "a good link")
            } else {
                p.host.setLocked(true)
                XCTAssertEqual(clock.looks, 0)
                clock.pass(0.1)
                p.host.setLocked(false)
                clock.pass(0.29)
                XCTAssertEqual(p.maker.asked.count, 0)
                clock.pass(0.02)
                XCTAssertEqual(p.maker.asked.count, 1, "half a second after READY")
            }
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    /// Its picture is over, and its next snapshot waits for the pane to be seen as another pane takes its turn.
    func testAPictureThatIsOverCostsNoLaterLook() async throws {
        let turn = EarlyPictureTurn(), a = try await covered(), b = try await pane(), clock = Clock(a.host)
        for p in [a, b] { p.host.early.turn = turn }
        a.host.dropPicture()
        // It has the turn from here on.
        begin(a)
        a.maker.answer()
        a.host.dropPicture()
        a.host.setLocked(true)
        begin(a)
        XCTAssertEqual(a.maker.asked.count, 2)
        begin(b)
        b.maker.answer()
        XCTAssertTrue(b.host.showsPicture)
        a.host.setLocked(false)
        clock.pass(0)
        XCTAssertEqual(a.maker.asked.count, 3)
        XCTAssertFalse(b.host.showsPicture, "one in the app")
    }

    /// Not yet is not no: a pane with no size so far, and one with a finger on it.
    func testAPaneThatCannotShowOneYetIsLookedAtAgain() async throws {
        let p = try await pane(), clock = Clock(p.host), frame = p.host.frame
        p.host.frame = .zero
        begin(p)
        clock.pass(1)
        XCTAssertEqual(p.maker.asked.count, 0)
        p.host.frame = frame
        p.host.layoutIfNeeded()
        clock.pass(0.25)
        XCTAssertEqual(p.maker.asked.count, 1)

        let q = try await pane(old: true), time = Clock(q.host), finger = Finger()
        XCTAssertTrue(q.host.gestureRecognizer(q.host.tapGR, shouldReceive: finger))
        begin(q)
        time.pass(1)
        XCTAssertEqual(q.maker.asked.count, 0)
        finger.now = .ended
        time.pass(0.25)
        XCTAssertEqual(q.maker.asked.count, 1)
        finger.now = .began
        q.maker.answer()
        XCTAssertFalse(q.host.showsPicture, "nor under a finger that came down since")
        finger.now = .ended
        time.pass(0.25)
        XCTAssertEqual(q.maker.asked.count, 2)
        q.maker.answer()
        XCTAssertTrue(q.host.showsPicture)
    }

    /// An action asks the computer, and its answer asks for more: what types belongs to the screen the action
    /// was run at. A picture came and went before the answer.
    func testWhatALateAnswerTypesGoesToNoOtherScreen() async throws {
        let rig = try await ServerEventsTests.Rig(revision: 18, creators: PaneFilesTests.creators(["write"]))
        defer { rig.stop(); Notice.shared.dismiss() }
        await rig.connect()
        rig.fake.reply("client.action", ["client_actions": [
            ["action": "pane.send_key", "args": ["key": "enter"] as JSONObject] as JSONObject, ["action": "client.tab.next"] as JSONObject,
        ]])
        let stream = TerminalStream(control: rig.server.control, sessionID: "session:1", blockID: "block:1a")
        let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        defer { host.stop() }
        var commands: [RexCommand] = [], skipped: [Int] = []
        host.onCommand = { commands.append($0) }
        let write = "com.superlogical.terminal.write"
        rig.fake.reply(write, [:])
        let runs: [@MainActor () -> Void] = [
            { host.performFromPalette(.server("dev-layout", nil)) },
            { host.runFromPalette("dev-layout", args: nil, title: "Dev Layout", run: ServerRun(left: {}, ended: { _ in }), skipped: { skipped.append($0) }) },
        ]
        for run in runs {
            commands = []
            Notice.shared.dismiss()
            run()
            for _ in 0..<2 { host.term.letGoOfTyping() }
            await wait("the answer") { commands == [.nextTab] && !stream.hasPendingInput }
            XCTAssertEqual(rig.fake.count(write), 0)
            XCTAssertEqual(Notice.shared.message, Messages.paneChanged)
        }
        XCTAssertEqual(skipped, [0], "no step that the app doesn't have")
        for (i, run) in runs.enumerated() {
            run()
            await wait("the key") { rig.fake.count(write) == i + 1 }
        }
    }

    /// A launch behind Face ID, with the tab's saved text under it.
    func testThePictureComesAsTheAppIsUnlockedOverTheSavedText() async throws {
        let p = try await pane(), clock = Clock(p.host), t = try underSavedText(p)
        defer { withExtendedLifetime(t.panes) {} }
        p.host.setLocked(true)
        begin(p)
        clock.pass(5)
        XCTAssertEqual(p.maker.asked.count, 0)
        p.host.setLocked(false)
        clock.pass(0)
        XCTAssertEqual(p.maker.asked.count, 1)
        p.maker.answer()
        XCTAssertTrue(p.host.showsPicture)
        p.host.evict()
    }

    func testNoneForAReaderOrVoiceOverOrACoveredPane() async throws {
        let setups: [(String, @MainActor (TerminalHost) -> Void)] = [
            ("VoiceOver", { $0.voiceOver = { true } }), ("board", { $0.setCovered(true) }), ("locked", { $0.setLocked(true) }),
            ("find", { $0.openFind(text: "x", focus: false) }), ("selecting", { $0.selecting = true }),
        ]
        for (name, setup) in setups {
            let p = try await pane(old: true)
            setup(p.host)
            begin(p)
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
        // A key's action, one from the palette, a file and Clear.
        var ran: Bool?
        let acts: [@MainActor () -> Void] = [
            { host.performFromPalette(.sendKey(KeyChord(mods: .ctrl, key: "c"))) }, { host.performFromPalette(.paste) },
            { host.runFromPalette("com.superlogical.terminal.reset", args: nil, title: "Reset", run: ServerRun(left: {}, ended: { ran = $0 }),
                                  skipped: { _ in }) },
            { host.performFromPalette(.server("com.superlogical.terminal.clear", nil)) },
            { host.performFromPalette(.files(.insertFile)) }, { host.performFromPalette(.files(.insertPath)) },
        ]
        for act in acts {
            Notice.shared.dismiss()
            act()
            XCTAssertEqual(Notice.shared.message, Messages.stillReconnecting)
        }
        XCTAssertEqual(ran, false)
        var commands: [RexCommand] = []
        host.onCommand = { commands.append($0) }
        host.performFromPalette(.command(.nextTab))
        XCTAssertEqual(commands, [.nextTab], "what only moves tabs and panes stays")
        XCTAssertEqual([asked, written], [0, 0])
        XCTAssertFalse(host.underSaved)
        XCTAssertTrue(files.refusesUnseen(nil) && files.isBehind(), "a file sent now would be typed by the computer")
        host.dropPicture()
        XCTAssertTrue(p.stream.isFenced)
        XCTAssertFalse(files.isBehind(), "the fence alone ends no upload")
        XCTAssertFalse(files.refusesUnseen(nil) || host.refusesUnseen())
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
                XCTAssertFalse(p.stream.hasPendingInput, "what was typed under it is gone")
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
            ("VoiceOver", {
                $0.voiceOver = { true }
                NotificationCenter.default.post(name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
            }),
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
        p.host.performFromPalette(.pageUp)
        XCTAssertNil(p.host.early.view)
        p.stream.send(text: "x\r")
        p.stream.fence.reset()
        XCTAssertFalse(p.stream.hasPendingInput, "nor after it went, behind the same fence")
    }

    /// A question that was open when the picture came, and one asked under it, answered at any time.
    func testNothingConfirmedAcrossItIsWritten() async throws {
        let p = try await pane(old: true)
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
        var fired = 0, screen = 1
        cap.onFire = { fired += 1 }
        cap.place = { (screen, false) }
        cap.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        let finger = UITouch()
        _ = cap.beginTracking(finger, with: nil)
        cap.endTracking(finger, with: nil)
        XCTAssertEqual(fired, 1)
        _ = cap.beginTracking(finger, with: nil)
        screen = 2
        cap.endTracking(finger, with: nil)
        XCTAssertEqual(fired, 1)
        _ = cap.beginTracking(finger, with: nil)
        cap.endTracking(finger, with: nil)
        XCTAssertEqual(fired, 2)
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

    /// The terminal has the new screen before the fence comes down: nobody saw it, so nothing uncovers it.
    func testTheRestoredScreenOfAPaneThatHadNoneStaysCovered() async throws {
        let p = try await covered()
        end(p)
        let restored = await eventually { p.host.hasScreen }
        XCTAssertTrue(restored && p.stream.isFenced)
        touch(p, drag: 40)
        p.host.performFromPalette(.copy)
        p.host.performFind(.open)
        XCTAssertTrue(p.host.showsPicture)
        XCTAssertFalse(p.host.findOpen)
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
        var now = UITouch.Phase.began
        override var phase: UITouch.Phase { now }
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
        for (old, drag, brings) in [(false, 0, true), (false, 40, false), (true, 0, false)] as [(Bool, CGFloat, Bool)] {
            let p = try await covered(old: old), name = "old \(old), drag \(drag)"
            var focused = 0
            p.host.onFocus = { focused += 1 }
            touch(p, drag: drag)
            XCTAssertEqual(focused, 1, name)
            XCTAssertEqual(p.host.hasKeyboard, brings, name)
            if brings { XCTAssertTrue(p.host.term.inputAccessoryView === p.host.keyBar, "with ✎ on it") }
            XCTAssertEqual(p.host.showsPicture, !old, name)
            var dropped = 0
            p.stream.onInputDropped = { dropped += 1 }
            p.stream.send(text: "x\r")
            XCTAssertEqual(dropped, 1, "\(name): nothing typed there is kept, also not behind the fence")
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
        let connected = host.inputStamp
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

        // The control connection goes and comes, and the pane's own data goes on.
        host.inputStamp = { [stream = p.stream] in stream.inputStamp }
        send.sendActions(for: .touchUpInside)
        stays("sent without a connection")
        XCTAssertEqual(Notice.shared.message, Messages.stillReconnecting)
        waits(true, "no connection")
        Notice.shared.dismiss()
        host.inputStamp = connected
        host.controlCameBack()
        waits(false, "connected again")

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
        host.streamStatus(.ended("closed"))
        stays("closed")
        XCTAssertFalse(send.isEnabled)
        XCTAssertEqual(send.accessibilityValue, Messages.thisPaneClosed)
        host.sendCompose()
        stays("sent to a pane that closed")
        XCTAssertEqual(Notice.shared.message, Messages.thisPaneClosed)
        Notice.shared.dismiss()
        host.streamStatus(.live)
        waits(false, "Undo Close")
        field.text = ""
        host.keyBar.compose.textViewDidChange(field)
        XCTAssertFalse(send.isEnabled, "nothing to send")
    }

    /// The pane closes under its picture: the stream's fence is gone, and no live screen comes.
    func testSendStaysOffWhenThePaneClosesUnderThePicture() async throws {
        let p = try await covered(), send = try sendButton(p)
        p.host.toggleCompose()
        p.host.keyBar.compose.field.text = "fix the tests"
        p.host.keyBar.compose.textViewDidChange(p.host.keyBar.compose.field)
        p.stream.fence.reset()
        p.host.streamStatus(.ended("closed"))
        XCTAssertFalse(p.stream.isFenced || p.host.showsPicture)
        XCTAssertFalse(send.isEnabled)
        XCTAssertEqual(p.host.composeSlot.text, "fix the tests")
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

    // MARK: The change to the live screen

    /// Input is the live pane's from the fence on, and the image stays until that screen is drawn.
    func testTheImageGoesOnceTheFirstLiveFrameHasShown() async throws {
        for old in [false, true] {
            // Its clock stands still: the longest wait for a frame never ends here.
            let p = try await covered(old: old), clock = Clock(p.host), image = try XCTUnwrap(p.host.early.view)
            var frames: [@MainActor () -> Void] = []
            p.host.early.afterFrame = { frames.append($1) }
            end(p)
            let parsed = await eventually { p.host.hasScreen }
            XCTAssertTrue(parsed)
            var atTheFall = false
            let falls = p.stream.fence.onDown
            p.stream.fence.onDown = { shown in
                falls?(shown)
                atTheFall = true
                XCTAssertFalse(p.host.showsPicture)
                XCTAssertTrue(image.superview === p.host, "nothing is drawn under it yet")
                XCTAssertFalse(image.isUserInteractionEnabled)
                XCTAssertTrue(p.host.gestureRecognizer(UITapGestureRecognizer(), shouldReceive: UITouch()))
            }
            p.stream.fence.arrived()
            let drawn = await eventually { atTheFall && frames.count == 1 }
            XCTAssertTrue(drawn)
            p.stream.fence.onDown = falls
            frames[0]()
            XCTAssertTrue(image.superview === p.host, "the first frame is with the GPU, and on the glass by the next")
            XCTAssertEqual(frames.count, 2)
            frames[1]()
            XCTAssertNil(image.superview)
            XCTAssertNil(p.host.early.leaving)
            clock.pass(1)
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    func testThePanesOwnFramesLetTheImageGo() async throws {
        let p = try await covered(), clock = Clock(p.host), image = try XCTUnwrap(p.host.early.view)
        await finish(p)
        let gone = await eventually { image.superview == nil }
        XCTAssertTrue(gone)
        withExtendedLifetime(clock) {}
    }

    /// A pane that draws nothing: the image goes after a while. One that is gone before the frame asks for none.
    func testTheImageWaitsForNoFrameForEver() async throws {
        for dropped in [false, true] {
            let p = try await covered(old: true), clock = Clock(p.host), image = try XCTUnwrap(p.host.early.view)
            var asked = 0
            p.host.early.afterFrame = { _, _ in asked += 1 }
            p.host.dropPicture(live: true)
            if dropped { p.host.dropPicture() }
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
            XCTAssertEqual(asked, dropped ? 0 : 1)
            XCTAssertEqual(image.superview == nil, dropped)
            clock.pass(EarlyPicture.longestSwap)
            XCTAssertNil(image.superview)
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    func testAnImageOnItsWayOutGoesWithWhateverEndsThePane() async throws {
        for (name, end) in enders where name != "fence" {
            let p = try await covered(old: true), image = try XCTUnwrap(p.host.early.view)
            p.host.dropPicture(live: true)
            XCTAssertTrue(image.superview === p.host, name)
            end(p.host)
            XCTAssertNil(image.superview, name)
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    /// The loader takes 150 ms to fade, longer than the image stays.
    func testTheLoaderIsNotSeenAsThePictureGoes() async throws {
        let p = try await pane(), loader = try XCTUnwrap(p.host.loader)
        begin(p)
        XCTAssertFalse(loader.isHidden)
        p.maker.answer()
        XCTAssertTrue(loader.isHidden)
        await finish(p)
        XCTAssertTrue(loader.isHidden)
        XCTAssertNil(p.host.loader)

        let q = try await covered()
        q.host.streamStatus(.reconnecting)
        XCTAssertEqual(q.host.loader?.isHidden, false, "no screen came: it goes on")
    }

    /// The old screen under a picture can be shown again at any time, and is then the one that was left.
    func testAnUncoveredScreenIsStillHeld() async throws {
        let p = try await covered(old: true), core = p.host.term.core
        XCTAssertTrue(core.isCatchUpHeld)
        touch(p)
        XCTAssertFalse(p.host.showsPicture)
        XCTAssertTrue(core.isCatchUpHeld && p.stream.isFenced)
        await finish(p)
        XCTAssertFalse(core.isCatchUpHeld)
    }

    func testTheKeptFrameOfAnAppThatWasAwayStaysUnderThePicture() async throws {
        let p = try await pane(old: true)
        // As the app left with this screen on show, and came back to a stream that catches up.
        XCTAssertTrue(p.host.away.left(showing: (40, 10), hasScreen: true, inWindow: true))
        p.host.term.holdWhileAway()
        begin(p)
        p.maker.answer()
        XCTAssertTrue(p.host.showsPicture && p.host.term.awayHold)
        await finish(p)
        XCTAssertFalse(p.host.term.awayHold)
    }
}
