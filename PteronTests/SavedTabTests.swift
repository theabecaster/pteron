import RexKit
import XCTest
@testable import Pteron

/// A tab's saved text over the live one (`SavedTabs`, `SavedTabView`): when it comes and goes, and that
/// nothing reaches the tab under it.
@MainActor
final class SavedTabTests: XCTestCase {
    private var hosts: [TerminalHost] = []

    override func tearDown() async throws {
        for host in hosts { host.evict() }
        hosts = []
        Notice.shared.dismiss()
    }

    /// A computer with one session of two tabs of one pane each, w1 on screen, and a terminal with a
    /// screen for each pane named.
    @MainActor private struct Rig {
        let app: AppModel
        let server: ServerConnection
        let panes: WindowPanes
        var window: WindowModel { app.front }
        var tabs: SavedTabs { app.front.savedTabs }

        func host(_ block: String) -> TerminalHost? {
            app.pool.host(for: .init(server: server.id, session: "work", block: block))
        }

        func sel(_ tab: String) -> Selection { Selection(serverID: server.id, sessionID: "work", windowID: tab) }
    }

    private func rig(screens: [String] = ["bw1"]) async throws -> Rig {
        let prefs = Prefs(defaults: try XCTUnwrap(UserDefaults(suiteName: "SavedTabTests-\(UUID().uuidString)")))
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
        for block in screens {
            let key = TerminalHostPool.Key(server: s.id, session: "work", block: block)
            let host = TerminalHost(stream: TerminalStream(control: s.control, sessionID: "work", blockID: block), sizing: .mirror,
                                    fontSize: 12, theme: ThemeStore.fallback)
            host.streamSnapshot("text of \(block)")
            app.pool.add(host, for: key)
            panes.take(host, key: key)
            hosts.append(host)
            let came = await eventually { host.hasScreen }
            XCTAssertTrue(came)
        }
        return Rig(app: app, server: s, panes: panes)
    }

    private func drop(_ r: Rig) {
        r.server.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        r.tabs.look()
    }

    private func tab(_ sel: Selection, canvas: CGSize = CGSize(width: 390, height: 700), rects: [CGRect?] = [nil]) -> SavedTab {
        SavedTab(selection: sel, address: "https://desk-rex.tail1234.ts.net", active: "b0", title: "zsh", canvas: canvas, reach: 0,
                 look: .init(font: "", size: 12), date: Date(),
                 panes: rects.enumerated().map { .init(block: "b\($0.offset)", rect: $0.element, text: "x", cols: 40, rows: 20) })
    }

    // MARK: When it goes

    func testTheViewStaysUntilTheActivePaneIsLive() {
        let sel = Selection(serverID: UUID(), sessionID: "s", windowID: "w"), tab = tab(sel)
        var f = SavedTabs.Facts(selection: sel, active: "b0", loaded: true)
        func step(live: Bool = false, closed: Bool = false, reading: Bool = false) -> SavedTabs.Step {
            SavedTabs.step(tab, f, live: live, closed: closed, reading: reading)
        }
        XCTAssertEqual(step(), .stay, "a stream that fails and tries again")
        XCTAssertEqual(step(live: true), .swap, "its own screen, or an early picture of it")
        XCTAssertEqual(step(live: true, reading: true), .stay, "not under the finger")
        XCTAssertEqual(step(closed: true, reading: true), .go, "the pane is gone")
        f.offline = true
        XCTAssertEqual(step(live: true), .stay, "the pane's own data may go on")
        f.offline = false
        f.active = "b1"
        XCTAssertEqual(step(), .go, "another pane is active")
        f.active = nil
        XCTAssertEqual(step(), .go, "the active one is no terminal")
        f = .init(selection: sel)
        XCTAssertEqual(step(live: true), .stay, "the tab isn't loaded yet")
        f.gone = true
        XCTAssertEqual(step(), .go, "read, and not there")
        f = .init(selection: sel, kept: false)
        XCTAssertEqual(step(), .go, "the computer was removed, or has another address")
        f = .init(selection: nil)
        XCTAssertEqual(step(), .stay, "a launch that waits for the computer")
        f.gone = true
        XCTAssertEqual(step(), .go, "closed, and no other tab to show")
    }

    // MARK: While offline

    /// Offline a moment ago, then closed in the app switcher: the text was live until then.
    func testATabWhoseStreamJustDroppedIsSavedWithTheDateOfTheDrop() async throws {
        let r = try await rig(), host = try XCTUnwrap(r.host("bw1"))
        host.streamFence(true, screen: true)
        let date = try XCTUnwrap(host.lastCurrent)
        XCTAssertFalse(host.hasLiveScreen)
        XCTAssertNil(r.window.saved)
        guard case .live(let source) = r.tabs.leaving() else { return XCTFail("nothing is saved") }
        let tab = try XCTUnwrap(source.read())
        XCTAssertEqual(tab.selection, r.sel("w1"))
        XCTAssertEqual(tab.date, date)
        XCTAssertTrue(tab.panes.first?.text.contains("text of bw1") == true)

        // It catches up: what is parsed may be half of a redraw.
        Array("\u{1B}[2J".utf8).withUnsafeBufferPointer { host.streamFeed($0) }
        guard case .keep = r.tabs.leaving() else { return XCTFail("half a screen over a whole one") }
    }

    /// Its first fence never went down, so nobody can say how old it is.
    func testAScreenThatWasNeverCurrentIsNotSaved() async throws {
        let r = try await rig()
        XCTAssertNil(r.host("bw1")?.lastCurrent)
        guard case .keep = r.tabs.leaving() else { return XCTFail("it would get a new date each time") }
    }

    func testATabWhoseComputerGoesShowsItsTextAndIsLocked() async throws {
        let r = try await rig(screens: ["bw1", "bw2"])
        let host = try XCTUnwrap(r.host("bw1"))
        host.streamFence(true, screen: true)
        let date = try XCTUnwrap(host.lastCurrent)
        drop(r)
        XCTAssertNil(r.window.saved)
        XCTAssertFalse(host.locked, "not before there is something over it")
        let came = await eventually { r.window.saved != nil }
        XCTAssertTrue(came)
        let saved = try XCTUnwrap(r.window.saved?.tab)
        XCTAssertEqual(saved.selection, r.sel("w1"))
        XCTAssertEqual(saved.date, date, "as old as the drop, not as the view")
        XCTAssertTrue(saved.panes.first?.text.contains("text of bw1") == true)
        XCTAssertTrue(host.locked && host.underSaved && !r.tabs.card)

        // Another tab: its own text, and never two locks or none.
        r.window.selection = r.sel("w2")
        r.tabs.look()
        XCTAssertNil(r.window.saved)
        XCTAssertFalse(host.locked)
        let second = await eventually { r.window.saved?.tab.selection == r.sel("w2") }
        XCTAssertTrue(second)
        XCTAssertTrue(try XCTUnwrap(r.host("bw2")).locked)

        // The computer is removed: the view and the lock go together.
        r.app.servers = []
        r.tabs.look()
        XCTAssertNil(r.window.saved)
        XCTAssertFalse(host.locked)
    }

    func testATabWithNothingToReadHasTheOfflineScreenAndNoLock() async throws {
        // A pane of another tab with a screen changes nothing.
        let r = try await rig(screens: ["bw2"])
        drop(r)
        let card = await eventually { r.tabs.card }
        XCTAssertTrue(card)
        XCTAssertNil(r.window.saved)
        XCTAssertFalse(try XCTUnwrap(r.host("bw2")).locked)
        r.server.phase = .online
        r.tabs.look()
        XCTAssertFalse(r.tabs.card)
    }

    func testATextThatCannotBeTakenLeavesTheOfflineScreen() async throws {
        let r = try await rig()
        r.tabs.read = { _ in nil }
        drop(r)
        let card = await eventually { r.tabs.card }
        XCTAssertTrue(card)
        XCTAssertNil(r.window.saved)
        XCTAssertFalse(try XCTUnwrap(r.host("bw1")).locked)
    }

    /// The text comes when the tab has changed, or the computer is back: it shows over nothing.
    func testATextThatComesTooLateIsDropped() async throws {
        for back in [true, false] {
            let r = try await rig()
            final class Gate: @unchecked Sendable {  // set on the main thread, read by the one reader
                let lock = NSLock()
                var asked = false, open = false
            }
            let gate = Gate()
            r.tabs.read = { source in
                gate.lock.withLock { gate.asked = true }
                while !gate.lock.withLock({ gate.open }) { try? await Task.sleep(for: .milliseconds(5)) }
                return source.read()
            }
            drop(r)
            let asked = await eventually { gate.lock.withLock { gate.asked } }
            XCTAssertTrue(asked)
            if back { r.server.phase = .online } else { r.window.selection = r.sel("w2") }
            r.tabs.look()
            gate.lock.withLock { gate.open = true }
            try? await Task.sleep(for: .milliseconds(100))
            XCTAssertNil(r.window.saved)
            XCTAssertFalse(try XCTUnwrap(r.host("bw1")).locked)
        }
    }

    /// Holds a read back until it is opened.
    private final class Gate: @unchecked Sendable {  // its state is only touched under the lock
        private let lock = NSLock()
        private var asked = false, isOpen = false
        var wasAsked: Bool { lock.withLock { asked } }
        func open() { lock.withLock { isOpen = true } }
        func read(_ source: SavedTabSource) async -> SavedTab? {
            lock.withLock { asked = true }
            while !lock.withLock({ isOpen }) { try? await Task.sleep(for: .milliseconds(5)) }
            return source.read()
        }
    }

    /// The pane's own data can say so while its computer is out of reach. Nobody looks between that and
    /// the end of the read.
    func testAPaneThatClosesLeavesTheOfflineScreenAndNoLock() async throws {
        for during in [true, false] {
            let r = try await rig(), gate = Gate(), host = try XCTUnwrap(r.host("bw1"))
            r.tabs.read = { await gate.read($0) }
            drop(r)
            let asked = await eventually { gate.wasAsked }
            XCTAssertTrue(asked)
            if during {
                host.streamStatus(.ended("closed"))
                gate.open()
            } else {
                gate.open()
                let came = await eventually { r.window.saved != nil }
                XCTAssertTrue(came)
                host.streamStatus(.ended("closed"))
                r.tabs.look()
            }
            let card = await eventually { r.tabs.card }
            XCTAssertTrue(card, "during the read: \(during)")
            XCTAssertNil(r.window.saved)
            XCTAssertFalse(host.locked)
        }
    }

    func testAWindowThatClosesDuringTheReadIsLeftAlone() async throws {
        let r = try await rig(), gate = Gate()
        var window: WindowModel? = WindowModel(app: r.app, later: true)
        weak let gone = window
        window?.selection = r.sel("w1")
        window?.savedTabs.read = { await gate.read($0) }
        r.server.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        window?.savedTabs.look()
        let asked = await eventually { gate.wasAsked }
        XCTAssertTrue(asked)
        window = nil
        XCTAssertNil(gone)
        gate.open()
        try? await Task.sleep(for: .milliseconds(100))
    }

    // MARK: Nothing reaches the tab under it

    private func covered() async throws -> Rig {
        let r = try await rig()
        r.window.saved = .init(tab: tab(r.sel("w1")))
        return r
    }

    func testOnlyCommandsThatLeadElsewhereRun() {
        let run: [RexCommand] = [.nextTab, .previousTab, .goToTab(2), .tabOverview, .goTo(.anything), .newSession, .settings,
                                 .nextSession, .previousSession, .jumpToWaiting, .toggleSidebar, .navigateBack, .fontBigger, .newTask]
        let bump: [RexCommand] = [.newTab, .splitRight, .splitDown, .splitLeft, .splitUp, .closePane, .closeTab, .renameTab, .nextPane,
                                  .previousPane, .toggleZoom, .clear, .find(.open), .balanceSplits, .closeOtherPanes, .moveToTab,
                                  .moveToNewTab, .moveTab(1), .moveTabToSession, .minimizeFloat, .minimizeAllFloats,
                                  .renameSession, .closeSession, .closeOtherTabs, .moveTabToNewWindow]
        for c in run { XCTAssertTrue(c.runsOverSavedTab, "\(c)") }
        for c in bump { XCTAssertFalse(c.runsOverSavedTab, "\(c)") }
    }

    /// The one question both of a window's handlers ask, also at a launch with no tab open yet: New Tab
    /// would open in another computer's session.
    func testACommandForTheTabUnderItIsTakenAndDoesNotRun() async throws {
        let r = try await rig()
        r.window.selection = nil
        r.window.saved = .init(tab: tab(r.sel("w1")))
        XCTAssertNil(r.window.current)
        XCTAssertFalse(r.window.takes(CommandRequest(command: .newTab)))
        let next = CommandRequest(command: .nextTab)
        XCTAssertTrue(r.window.takes(next))
        XCTAssertFalse(r.window.takes(next), "once")
        r.window.saved = nil
        XCTAssertTrue(r.window.takes(CommandRequest(command: .newTab)))
    }

    func testAPasteIsRefused() async throws {
        let r = try await covered()
        let host = try XCTUnwrap(r.host("bw1"))
        for paste in [{ host.paste("ls") }, { host.insertPath("/tmp ") }] {
            Notice.shared.dismiss()
            paste()
            XCTAssertEqual(Notice.shared.message, Messages.stillReconnecting)
        }
        r.window.saved = nil
        XCTAssertFalse(host.locked)
    }

    func testAPaneOfTheWindowThatComesLaterIsLockedAndOneThatLeavesIsNot() async throws {
        let r = try await covered()
        let host = try XCTUnwrap(r.host("bw1"))
        let key = TerminalHostPool.Key(server: r.server.id, session: "work", block: "bw1")
        r.panes.drop(host, key: key)
        XCTAssertFalse(host.locked)
        r.panes.take(host, key: key)
        XCTAssertTrue(host.locked)
        // The app's own lock is another reason, and outlasts this one.
        host.setLocked(true)
        r.window.saved = nil
        XCTAssertTrue(host.locked)
        host.setLocked(false)
        XCTAssertFalse(host.locked)
    }

    func testTheTabUnderItCannotBeClosedAndAnotherCan() async throws {
        let r = try await covered()
        let s = r.server
        func refused(_ close: () async -> Void) async -> Bool {
            Notice.shared.dismiss()
            await close()
            return Notice.shared.message == Messages.notClosed
        }
        let q = s.closeQuestion("work", .tabs(["w2", "w1"], keeping: "w3"), says: .several(2, agent: false))
        let block = await refused { await s.closeBlock("work", "bw1") }
        let blocks = await refused { await s.closeBlocks("work", ["bw1"]) }
        let tab = await refused { _ = await s.closeWindow("work", "w1") }
        let tabs = await refused { await s.closeWindows("work", ["w2", "w1"], asked: q) }
        let session = await refused { await s.destroySession("work") }
        XCTAssertTrue(block && blocks && tab && tabs && session)
        XCTAssertTrue(s.mayClose("work") { $0 == "w2" })
        XCTAssertTrue(s.mayClose("other") { _ in true })
        // Offline they fail in the words they always had.
        s.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        XCTAssertTrue(s.mayClose("work") { $0 == "w1" })
    }

    func testAnOpenPaletteLosesThePaneItWasOpenedOn() async throws {
        let r = try await rig()
        r.window.palette.open(.anything, target: GoToTarget(serverID: r.server.id, sessionID: "work", windowID: "w1", blockID: "bw1"))
        XCTAssertNotNil(r.window.goTo?.target)
        XCTAssertNotNil(r.window.palette.currentTarget())
        r.window.saved = .init(tab: tab(r.sel("w1")))
        XCTAssertNil(r.window.goTo?.target)
        XCTAssertNil(r.window.palette.currentTarget(), "nor does a question that opens it by itself take one")
        r.window.palette.close()
    }

    func testTheStripOffersNoNewTab() {
        var i = StripLayout.Input(width: 700)
        XCTAssertNotNil(StripLayout(i).frame(.newTab))
        i.hasNewTab = false
        XCTAssertNil(StripLayout(i).frame(.newTab))
    }

    // MARK: Where the panes go

    /// Two panes side by side, "a" active, as the screen would draw them.
    func testThePlacesTakenAreTheOnesDrawn() throws {
        func leaf(_ id: String, _ rect: CGRect) -> JSONObject { ["block_id": id, "rect": [rect.minX, rect.minY, rect.width, rect.height]] }
        let split: JSONObject = ["split_id": "s", "direction": "horizontal", "ratio": 0.5, "before": leaf("a", left), "after": leaf("b", right)]
        let layout: JSONObject = ["rect": [0, 0, 1, 1], "split": split]
        func block(_ id: String) -> JSONObject { ["block_id": id, "creator_name": "com.superlogical.terminal"] }
        let tiled: JSONObject = ["layer_id": "l", "kind": "tiled", "layout": layout, "blocks": [block("a"), block("b")]]
        let w = WindowInfo(["window_id": "w", "label": "w", "focused_block_id": "a", "layers": [tiled]])
        func rects(_ area: PaneArea, zoomed: Bool = false) -> [String: CGRect?]? {
            area.places(of: w, active: "a", zoomed: zoomed, fontSize: 12).map { Dictionary(uniqueKeysWithValues: $0.map { ($0.block, $0.rect) }) }
        }
        let wide = PaneArea(canvas: CGSize(width: 900, height: 600), reach: 0, minX: 0, crease: nil)
        XCTAssertEqual(rects(wide), ["a": left, "b": right])
        XCTAssertEqual(rects(wide, zoomed: true), ["a": nil])
        var narrow = wide
        narrow.canvas.width = 390
        XCTAssertEqual(rects(narrow), ["a": nil], "one pane at a time")
        XCTAssertNil(rects(PaneArea(canvas: .zero, reach: 0)), "not measured yet")
        // Partly folded, the divider is on the crease.
        var bent = wide
        bent.crease = CGRect(x: 470, y: 0, width: 20, height: 600)
        let a = try XCTUnwrap(rects(bent)?["a"] ?? nil)
        XCTAssertGreaterThan(a.width, left.width)
    }

    private let sel = Selection(serverID: UUID(), sessionID: "s", windowID: "w")
    private let left = CGRect(x: 0, y: 0, width: 0.5, height: 1), right = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)

    func testInTheSameAreaEveryPaneIsWhereItWas() {
        let canvas = CGSize(width: 800, height: 600), tab = tab(sel, canvas: canvas, rects: [left, right])
        let l = SavedTabLayout(tab, canvas: canvas, look: tab.look, rounded: true, bar: 0)
        XCTAssertTrue(l.same)
        XCTAssertEqual(l.places.map(\.pane.block), ["b0", "b1"])
        let area = CGSize(width: 794, height: 594)
        XCTAssertEqual(l.places[1].frame, PaneLayout.split(right, in: area).offsetBy(dx: 3, dy: 3))
        // The bar takes its height from the panes it reaches; they end where they did.
        let under = SavedTabLayout(tab, canvas: canvas, look: tab.look, rounded: true, bar: 44)
        XCTAssertEqual(under.places[1].frame.minY, 44)
        XCTAssertEqual(under.places[1].frame.maxY, l.places[1].frame.maxY)
    }

    func testInAnotherAreaOrFontOnlyTheActivePaneShows() {
        let canvas = CGSize(width: 800, height: 600), tab = tab(sel, canvas: canvas, rects: [left, right])
        let turned = SavedTabLayout(tab, canvas: CGSize(width: 600, height: 800), look: tab.look, rounded: false, bar: 0)
        let larger = SavedTabLayout(tab, canvas: canvas, look: .init(font: "", size: 14), rounded: false, bar: 0)
        for l in [turned, larger] {
            XCTAssertFalse(l.same)
            XCTAssertEqual(l.places.map(\.pane.block), ["b0"])
            XCTAssertNil(l.places[0].pane.rect)
        }
        XCTAssertEqual(turned.places[0].frame, CGRect(x: 0, y: 0, width: 600, height: 800))
    }

    func testAPaneKeepsItsGridOnlyWhereItWas() {
        let pane = tab(sel).panes[0], cell = CGSize(width: 10, height: 20)
        func grid(_ w: CGFloat, _ h: CGFloat, same: Bool) -> [Int] {
            let g = SavedTabLayout.grid(pane, same: same, size: CGSize(width: w, height: h), cell: cell)
            return [g.cols, g.rows]
        }
        XCTAssertEqual(grid(408, 412, same: true), [40, 20])
        XCTAssertEqual(grid(408, 368, same: true), [40, 18], "under the bar")
        XCTAssertEqual(grid(600, 800, same: false), [60, 40])
        XCTAssertEqual(grid(200, 400, same: true), [20, 20], "mirrored: it never fitted")
    }

    // MARK: Words

    func testTheBarSaysTheProblemAndOffersWhatHelps() {
        for kind in ConnectionProblem.Kind.allCases {
            let c = OfflineBar.Content.of(kind, computer: "desk", address: "ssh://desk.local")
            XCTAssertEqual(c.title, OfflineCopy.of(kind, server: "desk", address: "ssh://desk.local").title)
            XCTAssertEqual(c.button, OfflineAction.instead(of: kind).map { .act($0) } ?? .tryAgain, "\(kind)")
        }
        XCTAssertEqual(OfflineBar.Content.of(.signInRefused, computer: "desk", address: "").button, .act(.signInAgain),
                       "another try could lock the account")
        XCTAssertEqual(OfflineBar.Content.of(nil, computer: "desk", address: ""), .init(title: "Loading your sessions…", button: nil))
    }

    /// The offline screen opened from the bar goes back to the text also once the computer answers.
    func testTheOfflineScreenAlwaysCloses() async throws {
        XCTAssertTrue(Hosted.setAccessibility(on: true))
        defer { _ = Hosted.setAccessibility(on: false) }
        let r = try await rig(screens: [])
        for phase in [ServerConnection.Phase.offline(ConnectionProblem(kind: .notAnswering, detail: "test")), .online] {
            r.server.phase = phase
            var closed = 0
            let screen = OfflineScreen(server: r.server, overTab: true, onClose: { closed += 1 }, sidebarVisible: .constant(true))
            let window = Hosted.window(screen.environment(r.app).environment(r.window).environment(r.app.prefs))
            defer { window.isHidden = true }
            var button: NSObject?
            _ = await eventually {
                button = Hosted.accessibilityElements(in: window).first { $0.isAccessibilityElement && $0.accessibilityLabel == "Close" }
                return button != nil
            }
            XCTAssertTrue(try XCTUnwrap(button, "\(phase)").accessibilityActivate())
            XCTAssertEqual(closed, 1)
        }
    }

    func testLastSeen() {
        let now = Date()
        func text(_ seconds: TimeInterval) -> String { LastSeen.text(now.addingTimeInterval(-seconds), now: now) }
        XCTAssertEqual(text(-5), "Last seen just now")
        XCTAssertEqual(text(59), "Last seen just now")
        XCTAssertEqual(text(300), "Last seen 5 min ago")
        XCTAssertEqual(text(3600), "Last seen 1 hour ago")
        XCTAssertEqual(text(7300), "Last seen 2 hours ago")
        XCTAssertEqual(text(86400 * 3), "Last seen 3 days ago")
    }
}
