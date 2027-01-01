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
    private func ahead(_ n: Int = 1, sizing: SizingMode = .fit, _ text: String = "\u{1b}[?1004hready\r\n$ ") async throws -> Pane {
        let link = ScriptedEchoLink(writeDelay: .zero, opening: try opening(text)) { _ in await Task.yield() }
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let key = TerminalHostPool.Key(server: UUID(), session: "s", block: "b\(n)")
        let stream = link.stream(control: control, sessionID: "s", blockID: key.block, echoGate: nil)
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
        XCTAssertTrue(pane.host.stream.isParked, "nothing starts it but the one who loads panes ahead")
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
        for pane in [a, b] where pool.hostToShow(for: pane.key) != nil { pane.host.parkAhead() }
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

    func testWithNothingLeftToSpendNoPaneOffScreenStreams() async throws {
        let pane = try await ahead()
        pool.unseenSpent = true
        pool.settleWarm()
        XCTAssertTrue(pane.host.isParked)
        XCTAssertEqual(pool.ahead, [pane.key], "its screen is still here")
    }

    /// SwiftUI makes views it never puts on screen.
    func testAViewThatNeverCameOnScreenLeavesThePaneAhead() async throws {
        let pane = try await ahead()
        let c = PaneHostView.Container(pane.host, key: pane.key, pool: pool)
        pool.attach(c)
        pool.detach(c)
        await pause(0.1)
        XCTAssertTrue(pane.host.isAhead)
        XCTAssertTrue(pool.hostToShow(for: pane.key) === pane.host)
        XCTAssertFalse(pane.host.isParked)
    }

    /// Made with no window, it acts in the one that shows it.
    func testAPaneMadeWithoutAWindowReachesTheOneThatShowsIt() throws {
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "PaneAheadTests-\(UUID().uuidString)")))
        let model = AppModel(prefs: prefs, connect: false)
        let server = ServerConnection(config: ServerConfig(name: "Desk", url: ""), prefs: prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        let host = HostFactory(server: server, sessionID: "s", blockID: "b", model: model, pool: model.pool, prefs: prefs,
                               theme: ThemeStore.fallback).make()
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
