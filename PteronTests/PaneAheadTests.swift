@_spi(Bench) @testable import RexKit
import SwiftUI
import XCTest
@testable import Pteron

/// A pane that is loaded before anybody has looked at it (`TerminalHost.loadAhead`): its stream runs and its screen is
/// there, and that is all. Nothing on the computer or on the phone takes it for a pane that is open.
@MainActor
final class PaneAheadTests: XCTestCase {
    private var window: UIWindow!
    private var panes = PaneBaseline()
    private var pool: TerminalHostPool!

    override func setUp() async throws {
        panes = PaneBaseline()
        pool = TerminalHostPool()
        pool.power = { (lowPower: false, hot: false) }
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 600))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.isHidden = false
    }

    override func tearDown() async throws {
        for view in window.subviews { (view as? TerminalHost)?.evict(); view.removeFromSuperview() }
        pool.evictParked()
        window.rootViewController = nil
        window.isHidden = true
        window = nil
        pool = nil
        let gone = await panes.cleared()
        XCTAssertTrue(gone, "LEAKCHECK \(name): \(panes.left) panes left")
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    private struct Pane {
        let key: TerminalHostPool.Key
        let host: TerminalHost
        let link: ScriptedEchoLink
        let fit: FakeFitTransport
        /// What a program's clipboard writes put on the pasteboard.
        let copied: Copied
    }
    @MainActor
    private final class Copied { var texts: [String] = [] }

    /// A snapshot of a screen with `text`, and the pane's size behind it.
    private func opening(_ text: String) throws -> [UInt8] {
        let source = GhosttyCore(cols: 40, rows: 10)
        source.feed(Array(text.utf8))
        source.sync()
        return [UInt8](try XCTUnwrap(source.encodeSnapshot())) + ScriptedEchoLink.resize(cols: 40, rows: 10)
    }

    /// One of a tab nobody has opened, whose program asks for focus reports.
    private func ahead(_ n: Int = 1, sizing: SizingMode = .fit, on server: RexControl? = nil,
                       _ text: String = "\u{1b}[?1004hready\r\n$ ") async throws -> Pane {
        let link = ScriptedEchoLink(writeDelay: .zero, opening: try opening(text)) { _ in await Task.yield() }
        let control = server ?? RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        // The pane of `GlanceActionsTests.target`.
        let key = server == nil ? TerminalHostPool.Key(server: UUID(), session: "s", block: "b\(n)")
            : TerminalHostPool.Key(server: UUID(), session: "session:1", block: "block:1a")
        let stream = link.stream(control: control, sessionID: key.session, blockID: key.block, echoGate: nil)
        var made: Pane?
        let copied = Copied()
        pool.openAhead(key) {
            let fit = FakeFitTransport()
            let host = TerminalHost(stream: stream, sizing: sizing, fontSize: 12, theme: ThemeStore.fallback, claim: FitClaim(transport: fit, settle: {}))
            host.hardwareKeyboard = { false }
            host.leaveTiming = .init(settle: 0.02, claimGrace: 0.4, backgroundGrace: 0)
            host.term.core.clipboard.setSink { copied.texts.append($0) }
            made = Pane(key: key, host: host, link: link, fit: fit, copied: copied)
            return host
        }
        let pane = try XCTUnwrap(made)
        await wait("its screen") { pane.host.hasScreen && !stream.isFenced }
        return pane
    }

    private func copy(_ text: String) -> [UInt8] { Array("\u{1b}]52;c;\(Data(text.utf8).base64EncodedString())\u{7}".utf8) }

    private func show(_ pane: Pane) {
        pane.host.frame = window.bounds
        window.addSubview(pane.host)
        pane.host.appActiveChanged(true)
        pane.host.isActive = true
        pane.host.layoutIfNeeded()
    }

    func testAPaneAheadChangesNothingOnTheComputer() async throws {
        let pane = try await ahead()
        XCTAssertTrue(pane.host.isAhead)
        // Another client sizes it, and its program writes.
        pane.link.deliver(ScriptedEchoLink.resize(cols: 90, rows: 30))
        pane.link.deliver(Array("more\u{7}".utf8) + copy("secret"))
        await wait("the output") { pane.host.term.core.cols == 90 }
        pane.host.term.core.sync()
        // Longer than a pane waits before it looks at its size.
        pane.host.fitCheckDelay = 0.02
        await pause(0.2)
        XCTAssertEqual(pane.fit.calls, [], "no owner and no size")
        XCTAssertEqual(pane.link.written, [], "no focus report")
        XCTAssertEqual(pane.host.term.core.clipboard.deliveries, 0)
        XCTAssertEqual(pane.copied.texts, [])
        XCTAssertFalse(pane.host.isFrontPane)
        XCTAssertFalse(pane.host.inView)
        XCTAssertEqual(pane.host.term.metalLayerDrawableSize, CGSize(width: 1, height: 1), "and it is never drawn")
    }

    func testNobodyWhoActsOnAPaneFindsOneThatIsAhead() async throws {
        let pane = try await ahead()
        XCTAssertNil(pool.host(for: pane.key), "the palette, Compose, links and the saved tab ask here")
        XCTAssertTrue(pool.hostToShow(for: pane.key) === pane.host)
        XCTAssertNil(pane.host.stream.control.stream(block: pane.key.block), "the watch, notifications, ports and seen marks ask here")
        let news = pool.hostsChanged
        show(pane)
        XCTAssertTrue(pool.host(for: pane.key) === pane.host)
        XCTAssertNotNil(pane.host.stream.control.stream(block: pane.key.block))
        XCTAssertGreaterThan(pool.hostsChanged, news, "a row that found none looks again")
    }

    /// The copy is parsed, or still to be, as the person opens the tab.
    func testWhatWasCopiedUnseenStaysDroppedAsThePaneIsShown() async throws {
        let pane = try await ahead()
        pane.link.deliver(copy("before"))
        pane.host.term.core.feed(copy("just now"))
        show(pane)
        pane.host.term.core.sync()
        await pause(0.1)
        XCTAssertEqual(pane.copied.texts, [])
        await wait("the pane to be current") { !pane.host.stream.isFenced && pane.host.isFrontPane }
        await pause(0.05)
        pane.link.deliver(copy("seen"))
        await wait("a copy the person sees") { pane.copied.texts == ["seen"] }
    }

    func testTheBackgroundParksOneWithAScreenAndLetsGoOfOneWithout() async throws {
        let pane = try await ahead()
        let loading = TerminalHostPool.Key(server: UUID(), session: "s", block: "loading")
        pool.openAhead(loading) {
            TerminalHost(stream: ScriptedEchoLink(writeDelay: .zero, opening: [])
                .stream(control: RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test")),
                        sessionID: "s", blockID: "loading", echoGate: nil),
                         sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        }
        XCTAssertEqual(Set(pool.ahead), [pane.key, loading])
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(pane.host.isParked)
        XCTAssertTrue(pane.host.isAhead)
        XCTAssertEqual(pool.ahead, [pane.key])
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await pause(0.05)
        XCTAssertTrue(pane.host.stream.isParked, "nothing starts it but the person")
    }

    func testAMemoryWarningLetsPanesAheadGo() async throws {
        _ = try await ahead()
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertEqual(pool.ahead, [])
    }

    func testOneWhoseStreamEndedForGoodIsLetGo() async throws {
        let pane = try await ahead()
        pane.host.stream.moved(to: "other")
        await wait("the pane to go") { self.pool.ahead.isEmpty }
        XCTAssertNil(pool.hostToShow(for: pane.key))
    }

    /// The keyboard was up already, as with one on the desk or as it stays from the tab before. Nobody can have meant a
    /// key for a screen that wasn't on the display yet, Ctrl-C neither.
    func testNothingTypedBeforeThePaneWasSeenReachesItsProgram() async throws {
        for (n, sizing) in [SizingMode.fit, .mirror].enumerated() {
            let pane = try await ahead(n + 1, sizing: sizing, "ready\r\n$ ")
            show(pane)
            XCTAssertTrue(pane.host.stream.isFirstShowing)
            pane.host.term.insertText("x")
            pane.host.term.insertText("\u{3}")
            await wait("its first showing to be over") { !pane.host.stream.isFenced }
            XCTAssertFalse(pane.host.stream.isFirstShowing)
            pane.host.term.insertText("y")
            await wait("the next key") { !pane.link.written.isEmpty && !pane.host.stream.hasPendingInput }
            XCTAssertEqual(pane.link.written, ["y"], "\(sizing)")
            pane.host.evict()
            pane.host.removeFromSuperview()
        }
    }

    /// Those nobody opened go before the others, the least likely first, also as one that was whole long ago grows.
    func testTheLeastLikelyGoesAsThePanesGrow() async throws {
        let a = try await ahead(1), b = try await ahead(2), c = try await ahead(3)
        pool.aheadOrder = [b.key, a.key]
        pool.limits.count = 1
        a.link.deliver([UInt8](repeating: 0x61, count: 1 << 20))
        await wait("the others to go") { self.pool.ahead == [b.key] }
        XCTAssertNil(pool.hostToShow(for: a.key))
        XCTAssertNil(pool.hostToShow(for: c.key))
    }

    /// A pane that was open and streams on off screen grows too.
    func testAWarmPaneIsMeasuredAgainAsItGrows() async throws {
        let pane = try await ahead()
        show(pane)
        await wait("the visit") { !pane.host.stream.isFenced }
        pane.host.removeFromSuperview()
        await wait("it to stream off screen") { pane.host.isWarm }
        let before = pane.host.keptBytes
        pane.link.deliver((0..<4000).flatMap { Array("line \($0) of what its program wrote meanwhile\r\n".utf8) })
        await wait("its size to be read again") { pane.host.keptBytes > before }
        XCTAssertTrue(pane.host.isWarm)
        pool.limits.bytes = before
        pane.link.deliver((0..<4000).flatMap { Array("line \($0) of what its program wrote after that\r\n".utf8) })
        await wait("it to be over the limit") { self.pool.hostToShow(for: pane.key) == nil }
    }

    /// As it parks it is the newest of the parked ones, and it still goes before one the person was at.
    func testAPaneAheadNeverPushesOutOneThatWasVisited() async throws {
        let visited = try await ahead(1)
        show(visited)
        await wait("the visit") { !visited.host.stream.isFenced }
        visited.host.removeFromSuperview()
        await wait("it to be off screen") { visited.host.isWarm || visited.host.isParked }
        visited.host.park()
        let a = try await ahead(2), b = try await ahead(3)
        pool.aheadOrder = [a.key, b.key]
        pool.limits.count = 2
        for pane in [a, b] where pool.hostToShow(for: pane.key) != nil { pane.host.park() }
        XCTAssertTrue(pool.host(for: visited.key) === visited.host)
        XCTAssertEqual(pool.ahead, [a.key])
    }

    /// Its program writes more than a pane nobody sees may, before its screen came: there is nothing to keep.
    func testOneWithoutAScreenThatWritesTooMuchIsLetGo() async throws {
        let key = TerminalHostPool.Key(server: UUID(), session: "s", block: "loud")
        pool.openAhead(key) {
            TerminalHost(stream: ScriptedEchoLink(writeDelay: .zero, opening: [])
                .stream(control: RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test")),
                        sessionID: "s", blockID: key.block, echoGate: nil),
                         sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        }
        let host = try XCTUnwrap(pool.hostToShow(for: key)), chunk = [UInt8](repeating: 0x61, count: 90 * 1024)
        for _ in 0..<4 {
            chunk.withUnsafeBufferPointer { host.streamFeed($0) }
            await pause(1.05)
        }
        await wait("an end") { host.isParked || self.pool.hostToShow(for: key) == nil }
        XCTAssertFalse(host.hasScreen)
        XCTAssertNil(pool.hostToShow(for: key))
    }

    /// SwiftUI makes views it never puts on screen.
    func testAViewThatNeverCameOnScreenLeavesThePaneAhead() async throws {
        let pane = try await ahead()
        let c = PaneHostView.Container(pane.host, key: pane.key, pool: pool)
        pool.attach(c)
        // Nothing may stay warm now, so a pane that left would be set aside.
        pool.power = { (lowPower: true, hot: false) }
        pool.detach(c)
        XCTAssertFalse(pane.host.isSettling, "it has not left")
        await pause(0.1)
        XCTAssertTrue(pane.host.isAhead)
        XCTAssertTrue(pool.hostToShow(for: pane.key) === pane.host)
        XCTAssertFalse(pane.host.isParked)
    }

    // MARK: Between the view and the window

    /// One whose stream has brought `part` of its snapshot, 1 for all of it, or no byte yet (nil). `finish` brings what its
    /// socket of that moment owes: all of it where the stream began anew.
    private func partly(_ part: Double?, _ n: Int = 1, server: UUID = UUID()) async throws -> (pane: Pane, finish: @MainActor () async -> Void) {
        let text = (0..<400).map { "row \($0) of the history\r\n" }.joined() + "$ "
        let whole = try opening(text), cut = part.map { $0 == 1 ? whole.count : max(1, Int(Double(whole.count) * $0)) } ?? 0
        let link = ScriptedEchoLink(writeDelay: .zero, opening: []) { _ in await Task.yield() }
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let key = TerminalHostPool.Key(server: server, session: "s", block: "b\(n)")
        let stream = link.stream(control: control, sessionID: key.session, blockID: key.block, echoGate: nil)
        var made: Pane?
        pool.openAhead(key) {
            let fit = FakeFitTransport()
            let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback, claim: FitClaim(transport: fit, settle: {}))
            host.hardwareKeyboard = { false }
            host.leaveTiming = .init(settle: 0.02, claimGrace: 0.4, backgroundGrace: 0)
            made = Pane(key: key, host: host, link: link, fit: fit, copied: Copied())
            return host
        }
        let pane = try XCTUnwrap(made)
        await wait("its socket") { link.isOpen && stream.isLive }
        if cut > 0 { link.deliver(Array(whole.prefix(cut))) }
        if cut == whole.count { await wait("its screen") { pane.host.hasScreen } } else { await pause(0.05) }
        let sockets = link.sockets
        return (pane, { [unowned self] in
            await wait("a socket") { link.isOpen && stream.isLive }
            let has = link.sockets == sockets || link.goesOn ? cut : 0
            if has < whole.count { link.deliver(Array(whole.dropFirst(has))) }
        })
    }

    /// The view SwiftUI makes for the pane, in no window yet.
    private func view(_ pane: Pane) -> PaneHostView.Container {
        let c = PaneHostView.Container(pool.hostToShow(for: pane.key) ?? pane.host, key: pane.key, pool: pool)
        c.frame = window.bounds
        pool.attach(c)
        return c
    }

    private func enter(_ c: PaneHostView.Container) {
        window.addSubview(c)
        c.layoutIfNeeded()
        c.host.appActiveChanged(true)
        c.host.isActive = true
        c.host.layoutIfNeeded()
    }

    /// Its screen is drawn, the app finds it, and a key reaches its program once.
    private func assertWhole(_ pane: Pane, _ what: String) async {
        await wait("\(what): the pane to be current") { pane.host.stream.isCurrent && pane.host.hasScreen }
        XCTAssertTrue(pool.host(for: pane.key) === pane.host, what)
        XCTAssertGreaterThan(pane.host.term.metalLayerDrawableSize.width, 1, "\(what): it is drawn")
        XCTAssertFalse(pane.host.showsPicture, what)
        let before = pane.link.written.count
        pane.host.term.insertText("y")
        await wait("\(what): the key") { pane.link.written.count > before && !pane.host.stream.hasPendingInput }
        XCTAssertEqual(Array(pane.link.written.dropFirst(before)), ["y"], what)
    }

    private func leave(_ pane: Pane, _ c: PaneHostView.Container) {
        c.removeFromSuperview()
        pool.detach(c)
        pane.host.evict()
    }

    /// Whatever there is of a pane as the person opens it, and whoever took its room or its share of the link in the
    /// moment before its view is in the window: it ends with its screen and takes keys, in the terminal the view has.
    func testAPaneIsWholeWhateverEndedItBeforeItsViewCame() async throws {
        let ways: [(String, @MainActor (Pane) -> Void)] = [
            ("nobody", { _ in }),
            ("the one who loads", { self.pool.dropAhead($0.key) }),
            ("memory", { _ in NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil) }),
            ("the phone's state", { _ in
                self.pool.power = { (lowPower: true, hot: false) }
                self.pool.settleWarm()
                self.pool.power = { (lowPower: false, hot: false) }
            }),
            ("the limit", { pane in
                self.pool.limits.count = 0
                self.pool.limits.bytes = 0
                pane.host.park()
                self.pool.limits = ParkLimits()
            }),
            ("its stream", { $0.host.stream.moved(to: "other") }),
        ]
        for (way, lets) in ways {
            for (state, part) in [("no byte", nil), ("its first byte", 0), ("half", 0.5), ("all but the end", 0.999), ("whole", 1)] as [(String, Double?)] {
                let what = "\(way), \(state)", (pane, finish) = try await partly(part)
                let c = view(pane)
                lets(pane)
                // The end of a stream is told in a turn of its own.
                if way == "its stream" { await pause(0.02) }
                enter(c)
                await finish()
                await assertWhole(pane, what)
                leave(pane, c)
            }
        }
    }

    /// Whoever loads panes decides what ends for the pane on screen. The pool ends only what was left.
    func testAPaneThatDialsOnASlowLinkLeavesALoadAheadToItsLoader() async throws {
        let server = UUID()
        let (opened, _) = try await partly(nil, server: server)
        let c = view(opened)
        enter(c)
        let (pane, _) = try await partly(0.5, 2, server: server)
        for host in [opened.host, pane.host] { host.stream.control.measureForTesting(0.3) }
        XCTAssertTrue(pane.host.stream.loadsHistory)
        opened.host.stream.onOpening?()
        XCTAssertEqual(pool.ahead, [pane.key])
        XCTAssertFalse(pane.host.isParked)
        leave(opened, c)
    }

    /// The view of a tab that was left again at once never comes into a window.
    func testAPaneWhoseViewNeverCameIsFreeAllAlong() async throws {
        for part in [nil, 0.5, 1] as [Double?] {
            let (pane, _) = try await partly(part), c = view(pane)
            XCTAssertEqual(pool.ahead, [pane.key])
            XCTAssertNil(pane.host.superview)
            XCTAssertFalse(pane.host.stream.wasShown)
            pool.dropAhead(pane.key)
            XCTAssertNil(pool.hostToShow(for: pane.key))
            XCTAssertFalse(pane.host.stream.isLive, "its socket is gone")
            XCTAssertEqual(pane.fit.calls, [])
            pool.detach(c)
            XCTAssertNil(pool.hostToShow(for: pane.key))
        }
        // It ended with nothing to come back to.
        let (pane, _) = try await partly(0.5), c = view(pane)
        pane.host.park()
        XCTAssertNil(pool.hostToShow(for: pane.key))
        XCTAssertEqual(pool.parked, [])
        pool.detach(c)
    }

    /// Somebody else sized it, and it closed, while a cover hid its tab. Undo Close brings it back.
    func testAPaneThatClosedUnderACoverAfterItLostItsSizeIsWholeAgain() async throws {
        let (pane, finish) = try await partly(1), c = view(pane)
        enter(c)
        await assertWhole(pane, "before")
        pane.host.setSizing(.fit)
        await wait("its claim") { !pane.fit.calls.isEmpty && !pane.host.stream.isClaimPending && pane.host.stream.isCurrent }
        pane.host.streamResized(cols: 90, rows: 30, owner: "client:mac")
        XCTAssertFalse(pane.host.fitted, "another client has it")
        c.removeFromSuperview()
        pane.host.streamStatus(.ended("pane closed"))
        XCTAssertTrue(pane.host.paneClosed)
        pool.dropClosedPanes(server: pane.key.server)
        XCTAssertNil(pool.hostToShow(for: pane.key))
        XCTAssertFalse(pane.host.paneClosed)
        let sockets = pane.link.sockets
        enter(c)
        await wait("its stream") { pane.link.sockets > sockets }
        await finish()
        await assertWhole(pane, "after")
        leave(pane, c)
    }

    /// As with a screen that Undo Close gives up while a cover hides its tab.
    func testOneThatWasLetGoAndComesIntoTheWindowIsAPaneAgain() async throws {
        for part in [nil, 0.5, 1] as [Double?] {
            let (pane, finish) = try await partly(part), c = view(pane)
            pane.host.evict()
            XCTAssertNil(pool.hostToShow(for: pane.key))
            enter(c)
            XCTAssertTrue(pool.host(for: pane.key) === pane.host)
            await finish()
            await assertWhole(pane, "\(part ?? 0)")
            leave(pane, c)
        }
    }

    /// The pane got another terminal meanwhile: both views are about that one.
    func testAViewWhoseTerminalWasReplacedShowsTheNewOne() async throws {
        let (old, _) = try await partly(1), c = view(old)
        old.host.evict()
        let (pane, _) = try await partly(1)
        c.key = pane.key
        enter(c)
        XCTAssertTrue(c.host === pane.host && c.owns)
        XCTAssertNil(old.host.superview)
        await assertWhole(pane, "the new one")
        leave(pane, c)
    }

    /// Two windows open the same tab. The pane stays with one of them, and whole.
    func testTwoViewsOfOnePane() async throws {
        for part in [nil, 0.5, 1] as [Double?] {
            let (pane, finish) = try await partly(part)
            let a = view(pane), b = view(pane)
            pool.dropAhead(pane.key)
            enter(a)
            XCTAssertTrue(a.owns)
            pool.detach(b)
            XCTAssertTrue(a.owns && pool.host(for: pane.key) === pane.host)
            await finish()
            await assertWhole(pane, "\(part ?? 0)")
            leave(pane, a)
        }
    }

    /// A full-screen cover takes the tab out of its window and leaves its view. What the system wants back meanwhile it
    /// gets, and the pane starts again in its view.
    func testAPaneUnderACoverIsWholeAfterAMemoryWarning() async throws {
        let (pane, finish) = try await partly(1), c = view(pane)
        enter(c)
        await assertWhole(pane, "before")
        pool.power = { (lowPower: true, hot: false) }
        c.removeFromSuperview()
        await wait("it to park") { pane.host.isParked }
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertNil(pool.host(for: pane.key))
        enter(c)
        await finish()
        await assertWhole(pane, "after")
        leave(pane, c)
    }

    /// Its stream ends, and the person opens the tab before anybody has heard of that.
    func testOneWhoseStreamEndsAsItIsShownStartsAgain() async throws {
        for sizing in [SizingMode.fit, .mirror] {
            let pane = try await ahead(sizing: sizing)
            pane.host.stream.moved(to: "other")
            XCTAssertTrue(pane.host.stream.isParked)
            XCTAssertFalse(pane.host.isParked)
            show(pane)
            XCTAssertFalse(pane.host.stream.isParked, "in the same turn")
            await wait("the pane to be current, \(sizing)") { pane.host.stream.isLive && pane.host.stream.isCurrent }
            XCTAssertTrue(pool.hostToShow(for: pane.key) === pane.host)
            pane.host.evict()
            pane.host.removeFromSuperview()
        }
    }

    /// The parser was behind, so the copy is still unread as the person opens the tab.
    func testACopyThatIsReadAfterThePaneIsShownStaysDroppedToo() async throws {
        let pane = try await ahead()
        var holds = true
        pane.link.pong = { await eventually { !holds } }
        pane.host.stream.pauseReading()
        // The message that is read already is passed on, and the next one waits.
        pane.link.deliver(Array("more\r\n".utf8))
        pane.link.deliver(copy("unread"))
        show(pane)
        await pause(0.1)
        pane.host.stream.resumeReading()
        await pause(0.05)
        // No pong comes past a message that nobody has read.
        holds = false
        await wait("the pane to be current") { pane.host.stream.isCurrent && pane.host.isFrontPane }
        await pause(0.05)
        XCTAssertEqual(pane.copied.texts, [])
        pane.link.deliver(copy("seen"))
        await wait("a copy the person sees") { pane.copied.texts == ["seen"] }
    }

    /// The copy was on its way as the person opened the tab, and comes before the pong to the ping of that moment.
    func testACopyThatComesBeforeThePongIsDropped() async throws {
        for sizing in [SizingMode.fit, .mirror] {
            let pane = try await ahead(sizing: sizing)
            var holds = true
            pane.link.pong = { await eventually { !holds } }
            show(pane)
            await pause(0.05)
            pane.link.deliver(copy("on its way"))
            await pause(0.05)
            holds = false
            await wait("the pane to be current, \(sizing)") { pane.host.stream.isCurrent && pane.host.isFrontPane }
            await pause(0.05)
            XCTAssertEqual(pane.copied.texts, [])
            pane.link.deliver(copy("seen"))
            await wait("a copy the person sees, \(sizing)") { pane.copied.texts == ["seen"] }
            pane.host.evict()
            pane.host.removeFromSuperview()
        }
    }

    /// The app leaves and comes back before the pane was seen. The frame kept from before isn't the one that counts.
    func testAFrameFromBeforeTheBackgroundIsNotTheFirstShowing() async throws {
        let pane = try await ahead(sizing: .mirror, "old\r\n$ "), fence = pane.host.stream.fence
        var holds = true
        pane.link.pong = { await eventually { !holds } }
        show(pane)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(pane.host.term.awayHold)
        pane.link.deliver(Array("\u{1b}[2Jnew".utf8))
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertTrue(pane.host.stream.isFirstShowing)
        var held: [Bool] = []
        let present = try XCTUnwrap(fence.present)
        fence.present = { [weak term = pane.host.term] done in
            present {
                held.append(term?.core.isCatchUpHeld != false)
                done()
            }
        }
        holds = false
        await wait("the pane to be current") { pane.host.stream.isCurrent }
        XCTAssertFalse(held.isEmpty)
        XCTAssertFalse(held.contains(true))
    }

    /// The program asked for focus reports a moment before the person opens the tab, and the app hears of that after.
    func testAProgramHearsOnceThatItHasTheFocus() async throws {
        let pane = try await ahead(sizing: .mirror, "ready\r\n$ ")
        pane.host.term.core.feed(Array("\u{1b}[?1004h".utf8))
        pane.host.term.core.sync()
        show(pane)
        await wait("the report") { !pane.link.written.isEmpty }
        await pause(0.1)
        XCTAssertEqual(pane.link.written, ["\u{1b}[I"])
    }

    /// The watch answers a pane that is only loaded, and the person opens it and types before that answer is in, and
    /// after the job has given up waiting for it. Rex orders no two writes that are out together.
    func testAKeyWaitsForAnAnswerFromTheWatchThatIsStillOut() async throws {
        let write = GlanceActionsTests.write
        for live in [false, true] {
            let w = try await GlanceActionsTests.World()
            defer { w.fake.stop() }
            if live { try await w.connect() }
            defer { w.server.control.disconnect() }
            let pane = try await ahead(sizing: .mirror, on: w.server.control, "ready\r\n$ ")
            w.fake.hold([write])
            var parts = GlanceActions.Parts()
            parts.answerLimit = 7
            parts.sleep = { [fake = w.fake] limit in
                if limit == 7 { _ = await eventually { fake.count(write) == 1 } } else { try? await Task.sleep(for: .seconds(60)) }
            }
            let actions = GlanceActions(parts: parts)
            actions.enabled = { true }
            actions.channel = { [model = w.model, server = w.server] in
                live ? LiveActionChannel(server) : model.actionChannel(to: $0, fromNotification: $1)
            }
            let end = await actions.handle(w.action())
            XCTAssertEqual(end, .unconfirmed)

            show(pane)
            await wait("the pane to be current, live \(live)") { pane.host.stream.isCurrent }
            pane.host.stream.send(text: "y")
            await pause(0.1)
            XCTAssertEqual(pane.link.written, [], "live \(live)")
            w.fake.release()
            await wait("the key, live \(live)") { pane.link.written == ["y"] }
            XCTAssertEqual(w.writes.count, 1, "and it is never sent again")
            pane.host.evict()
            pane.host.removeFromSuperview()
        }
    }

    /// The benchmark measures the first pane the person opens.
    func testTheProbeNeverPicksAPaneAhead() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("perf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let probe = try XCTUnwrap(PerfProbe.make(name: "ahead", directory: folder))
        let pane = try await ahead()
        probe.paneOpened(pane.host)
        XCTAssertFalse(probe.tracks(pane.host))
    }

    /// Made by the app, for a pane whose agent works and whose draft holds a file, on a computer that hasn't said how it
    /// takes files. None of that is anybody's business before the person opens the tab.
    func testOneThatTheAppMakesAsksAndSendsNothingUntilItIsShown() async throws {
        let rig = try await ServerEventsTests.Rig(revision: 18, creators: PaneFilesTests.creators(nil, api: false))
        defer { rig.stop() }
        for method in FileMethod.allCases { rig.fake.reply(method.full, .error(code: "method_not_found", status: 404)) }
        rig.fake.reply("\(ServerEventsTests.terminal).process", ["foreground": ["name": "claude"] as JSONObject])
        await rig.connect()
        await rig.server.attach("session:1")
        await wait("the pane and its agent") {
            rig.server.blockInfo(session: "session:1", block: "block:1a") != nil
                && TypingAids.for(rig.server.currentMeta("block:1a")) == .prose
        }
        let key = TerminalHostPool.Key(server: rig.server.id, session: "session:1", block: "block:1a")
        let slot = pool.composeSlots.slot(for: key)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ahead-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        slot.folder = folder
        slot.open = true
        slot.draft.files = [try XCTUnwrap(DraftFile(FileStaging.stage(data: Data("x".utf8), as: "a.txt", in: folder)))]
        // Its stream gets no further than this.
        rig.fake.hold(["data.connect"])
        func asked() -> Int { FileMethod.allCases.reduce(0) { $0 + rig.fake.count($1.full) } }

        pool.openAhead(key) {
            HostFactory(server: rig.server, sessionID: key.session, blockID: key.block, model: nil, pool: self.pool, prefs: rig.model.prefs,
                        theme: ThemeStore.fallback).make(ahead: true)
        }
        let host = try XCTUnwrap(pool.hostToShow(for: key))
        // A view that SwiftUI makes and never shows brings it up to date, and so does news of the computer.
        host.refreshFiles()
        await pause(0.2)
        XCTAssertEqual(asked(), 0)
        XCTAssertEqual(slot.draft.files.map(\.prepared), [false])
        XCTAssertEqual(host.term.typingAids, .raw)

        host.frame = window.bounds
        window.addSubview(host)
        XCTAssertEqual(host.term.typingAids, .prose, "before the keyboard can come up for it")
        await wait("the draft's file to be made ready") { slot.draft.files.allSatisfy(\.prepared) }
        await wait("each question") { asked() == FileMethod.allCases.count }
        await pause(0.05)
        XCTAssertEqual(asked(), FileMethod.allCases.count, "once")
    }

    /// Made with no window, it acts in the one that shows it.
    func testAPaneMadeWithoutAWindowReachesTheOneThatShowsIt() throws {
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "PaneAheadTests-\(UUID().uuidString)")))
        let model = AppModel(prefs: prefs, connect: false)
        let server = ServerConnection(config: ServerConfig(name: "Desk", url: ""), prefs: prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        let host = HostFactory(server: server, sessionID: "s", blockID: "b", model: model, pool: model.pool, prefs: prefs,
                               theme: ThemeStore.fallback).make(ahead: true)
        defer { host.stop() }
        host.onCommand?(.splitRight)
        XCTAssertNil(model.front.lastCommand, "no window, no command")
        let panes = WindowPanes()
        panes.appWindow = model.front
        panes.take(host, key: .init(server: server.id, session: "s", block: "b"))
        host.onCommand?(.splitRight)
        XCTAssertEqual(model.front.lastCommand?.command, .splitRight)
    }
}
