import CoreText
import RexKit
import SwiftUI
import XCTest
@testable import Pteron

/// The chosen font through a launch, a removal and another pick, and what a pane asks the computer
/// for meanwhile.
@MainActor
final class TerminalFontsTests: XCTestCase {
    private let menlo = FontChoice(family: "Menlo", regular: "Menlo-Regular")
    private var window: UIWindow!

    override func setUp() async throws {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.isHidden = false
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
    }

    /// What iOS has, as a test says it. An answer can be held back.
    @MainActor
    private final class Fonts {
        var has: [String: TerminalFace.Found] = [:]
        var asked: [String] = []
        var held = false
        func look(_ choice: FontChoice) async -> TerminalFace.Found {
            asked.append(choice.regular)
            let found = has[choice.regular] ?? .missing
            while held { try? await Task.sleep(for: .milliseconds(5)) }
            return found
        }

        /// What was asked of iOS, and what it then has.
        var requested: [String] = []
        var givesWhenAsked: [String: TerminalFace.Found] = [:]
        var askHeld = false
        func ask(_ choice: FontChoice) async {
            requested.append(choice.regular)
            while askHeld { try? await Task.sleep(for: .milliseconds(5)) }
            has.merge(givesWhenAsked) { $1 }
        }
    }

    private func prefs(_ choice: FontChoice? = nil) throws -> Prefs {
        let d = try XCTUnwrap(UserDefaults(suiteName: "fonts-\(UUID().uuidString)"))
        let p = Prefs(defaults: d)
        p.terminalFont = choice
        return p
    }

    private func ready(_ choice: FontChoice) -> TerminalFace.Found { TerminalFace.find(choice) }

    private func eventually(_ seconds: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    private func changed() {
        NotificationCenter.default.post(name: Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String), object: nil)
    }

    // MARK: The choice

    func testTheChoiceIsSavedAndPteronsOwnIsNone() throws {
        let d = try XCTUnwrap(UserDefaults(suiteName: "fonts-\(UUID().uuidString)"))
        XCTAssertNil(Prefs(defaults: d).terminalFont)
        Prefs(defaults: d).terminalFont = menlo
        XCTAssertEqual(Prefs(defaults: d).terminalFont, menlo)
        Prefs(defaults: d).terminalFont = nil
        XCTAssertNil(Prefs(defaults: d).terminalFont)
    }

    func testNothingChosenLooksForNothingAndWaitsForNothing() async throws {
        let fonts = Fonts(), t = TerminalFonts(prefs: try prefs(), look: fonts.look, ask: fonts.ask)
        XCTAssertFalse(t.waiting)
        changed()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fonts.asked, [])
        XCTAssertNil(t.face)
    }

    func testAPickThatIsRefusedChangesNothing() async throws {
        let p = try prefs(), fonts = Fonts(), t = TerminalFonts(prefs: p, look: fonts.look, ask: fonts.ask)
        fonts.has = ["Menlo-Regular": ready(menlo), "Helvetica": .notFixedWidth]
        let taken = await t.choose(menlo)
        XCTAssertEqual(taken, ready(menlo))
        let refused = await t.choose(FontChoice(family: "Helvetica", regular: "Helvetica"))
        XCTAssertEqual(refused, .notFixedWidth)
        XCTAssertEqual(p.terminalFont, menlo)
        XCTAssertEqual(t.face?.choice, menlo)
        // The bundled font in the picker is the way back, as the row is.
        _ = await t.choose(FontChoice(family: FontChoice.pteron, regular: "MesloLGS-NF-Regular"))
        XCTAssertNil(p.terminalFont)
        XCTAssertNil(t.face)
    }

    func testRemovedFontFallsBackAndComesBack() async throws {
        let p = try prefs(menlo), fonts = Fonts()
        fonts.has = ["Menlo-Regular": ready(menlo)]
        let t = TerminalFonts(prefs: p, look: fonts.look, ask: fonts.ask)
        let there = await eventually { t.face != nil }
        XCTAssertTrue(there)
        XCTAssertFalse(t.waiting)
        fonts.has = [:]
        changed()
        let gone = await eventually { t.missing }
        XCTAssertTrue(gone)
        XCTAssertNil(t.face)
        XCTAssertEqual(p.terminalFont, menlo, "still the choice")
        XCTAssertEqual(FontRows.value(p.terminalFont, missing: t.missing), "Not Installed")
        fonts.has = ["Menlo-Regular": ready(menlo)]
        changed()
        let back = await eventually { t.face != nil }
        XCTAssertTrue(back)
        XCTAssertFalse(t.missing)
        XCTAssertEqual(FontRows.value(p.terminalFont, missing: t.missing), "Menlo")
    }

    /// Fonts can come or go because of the pick itself: the pick still counts.
    func testAPickSurvivesAChangeOfTheInstalledFonts() async throws {
        let courier = FontChoice(family: "Courier", regular: "Courier")
        let p = try prefs(menlo), fonts = Fonts()
        fonts.has = ["Menlo-Regular": ready(menlo), "Courier": ready(courier)]
        let t = TerminalFonts(prefs: p, look: fonts.look, ask: fonts.ask)
        let there = await eventually { t.face != nil }
        XCTAssertTrue(there)
        fonts.held = true
        async let picked = t.choose(courier)
        let asked = await eventually { fonts.asked.last == "Courier" }
        XCTAssertTrue(asked)
        changed()
        fonts.held = false
        let found = await picked
        XCTAssertEqual(found, ready(courier))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(t.face?.choice, courier, "the look for the font before it is not shown")
    }

    /// Removed after the look found it and before the pick took it.
    func testAPickOfAFontRemovedMeanwhileIsRefused() async throws {
        let p = try prefs(), fonts = Fonts()
        fonts.has = ["Menlo-Regular": ready(menlo)]
        let t = TerminalFonts(prefs: p, look: fonts.look, ask: fonts.ask)
        fonts.held = true
        let choice = menlo
        async let picked = t.choose(choice)
        let asked = await eventually { fonts.asked == ["Menlo-Regular"] }
        XCTAssertTrue(asked)
        fonts.has = [:]
        changed()
        try await Task.sleep(for: .milliseconds(30))
        fonts.held = false
        let found = await picked
        XCTAssertEqual(found, .missing)
        XCTAssertNil(p.terminalFont)
        XCTAssertNil(t.face)
    }

    func testLaunchWaitEnds() async throws {
        let fonts = Fonts()
        fonts.held = true
        fonts.has = ["Menlo-Regular": ready(menlo)]
        let t = TerminalFonts(prefs: try prefs(menlo), wait: .milliseconds(60), look: fonts.look, ask: fonts.ask)
        XCTAssertTrue(t.waiting)
        let ended = await eventually { !t.waiting }
        XCTAssertTrue(ended)
        XCTAssertNil(t.face, "Meslo meanwhile")
        XCTAssertFalse(t.missing, "not known yet")
        fonts.held = false
        let late = await eventually { t.face != nil }
        XCTAssertTrue(late, "a late font is an ordinary change")
    }

    /// iOS gives a font of another app to a new launch only when asked.
    func testALaunchAsksForAnInstalledFontAndTakesIt() async throws {
        let p = try prefs(menlo), fonts = Fonts()
        fonts.givesWhenAsked = ["Menlo-Regular": ready(menlo)]
        let t = TerminalFonts(prefs: p, wait: .seconds(60), look: fonts.look, ask: fonts.ask)
        let there = await eventually { t.face != nil }
        XCTAssertTrue(there)
        XCTAssertFalse(t.missing)
        XCTAssertFalse(t.waiting)
        XCTAssertEqual(fonts.requested, ["Menlo-Regular"])
        XCTAssertFalse(p.terminalFontGone, "the next launch asks too")
    }

    /// iOS shows a dialog for a font it doesn't have: one, not one at every launch.
    func testAMissingFontIsAskedForOnce() async throws {
        let p = try prefs(menlo), fonts = Fonts()
        for _ in 0..<3 {
            let t = TerminalFonts(prefs: p, look: fonts.look, ask: fonts.ask)
            let gone = await eventually { t.missing }
            XCTAssertTrue(gone)
            changed()
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(fonts.requested, ["Menlo-Regular"])
        XCTAssertEqual(p.terminalFont, menlo, "still the choice")
        // Picked again, it is asked for at the next launch again.
        let t = TerminalFonts(prefs: p, look: fonts.look, ask: fonts.ask)
        fonts.has = ["Menlo-Regular": ready(menlo)]
        _ = await t.choose(menlo)
        XCTAssertFalse(p.terminalFontGone)
    }

    /// Going back to Pteron's font while iOS is asked for the other one stays.
    func testUseOwnWhileAskingStays() async throws {
        let p = try prefs(menlo), fonts = Fonts()
        fonts.askHeld = true
        fonts.givesWhenAsked = ["Menlo-Regular": ready(menlo)]
        let t = TerminalFonts(prefs: p, look: fonts.look, ask: fonts.ask)
        let asked = await eventually { !fonts.requested.isEmpty }
        XCTAssertTrue(asked)
        t.useOwn()
        fonts.askHeld = false
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(t.face)
        XCTAssertFalse(t.missing)
        XCTAssertFalse(p.terminalFontGone)
    }

    // MARK: A pane

    private func pane() -> (host: TerminalHost, transport: FakeFitTransport) {
        let transport = FakeFitTransport()
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let stream = TerminalStream(control: control, sessionID: "s", blockID: "b1")
        let host = TerminalHost(stream: stream, sizing: .fit, fontSize: 12,
                                theme: ThemeStore.fallback, claim: FitClaim(transport: transport, settle: {}))
        host.hardwareKeyboard = { false }
        host.frame = window.bounds
        window.addSubview(host)
        host.layoutIfNeeded()
        return (host, transport)
    }

    private func resizes(_ t: FakeFitTransport) -> [String] { t.calls.filter { $0.hasPrefix("resize") } }

    private func grid(_ host: TerminalHost) -> String {
        let g = TerminalLayout.fitGrid(in: host.bounds.size, cell: host.term.cellSize)
        return "resize \(g.cols)x\(g.rows)"
    }

    private func menloFace() throws -> TerminalFace {
        guard case .ready(let face) = TerminalFace.find(menlo) else { return try XCTUnwrap(nil, "no Menlo") }
        return face
    }

    /// A pane in the app's own view, which hears of the font only from the app's model.
    /// The launch's look is held until `end` ends the wait its way.
    private func launch(finds: Bool, wait: Duration = .seconds(60), end: (Fonts) -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async throws -> TerminalHost {
        UserDefaults.standard.set("none", forKey: "focus")
        defer { UserDefaults.standard.removeObject(forKey: "focus") }
        let p = try prefs(menlo), fonts = Fonts()
        fonts.held = true
        if finds { fonts.has = ["Menlo-Regular": ready(menlo)] }
        let model = AppModel(prefs: p, connect: false, fonts: TerminalFonts(prefs: p, wait: wait, look: fonts.look, ask: fonts.ask))
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: p, notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers.append(server)
        let transport = FakeFitTransport(), pool = TerminalHostPool()
        let host = TerminalHost(stream: TerminalStream(control: server.control, sessionID: "s", blockID: "b1"), sizing: .fit,
                                waitsForFont: true, fontSize: CGFloat(p.fontSize), theme: ThemeStore.fallback,
                                claim: FitClaim(transport: transport, settle: {}))
        host.hardwareKeyboard = { false }
        pool.add(host, for: TerminalHostPool.Key(server: server.id, session: "s", block: "b1"))
        let pane = PaneView(server: server, sessionID: "s", blockID: "b1", active: false, onFocus: {})
        window.rootViewController = UIHostingController(rootView: pane.environment(model).environment(p).environment(pool))
        window.makeKeyAndVisible()
        let fenced = await eventually { host.window != nil && host.stream.isClaimPending }
        XCTAssertTrue(fenced, "the screen is held as for a claim on its way", file: file, line: line)
        if wait > .seconds(1) {
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(transport.calls, [], "no size before the font is known", file: file, line: line)
        }
        end(fonts)
        let claimed = await eventually { !self.resizes(transport).isEmpty && !host.stream.isClaimPending }
        XCTAssertTrue(claimed, "the pane claims and its fence can fall", file: file, line: line)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(resizes(transport), [grid(host)], file: file, line: line)
        fonts.held = false
        window.rootViewController = nil
        host.evict()
        return host
    }

    func testAPaneThatWaitedClaimsOnceInTheFont() async throws {
        let host = try await launch(finds: true) { $0.held = false }
        XCTAssertEqual(host.face?.choice, menlo)
        XCTAssertEqual(host.term.cellSize, GhosttyGlyphAtlas(face: try menloFace(), pointSize: host.fontSize,
                                                             scale: UIScreen.main.scale).metrics.cellSizePoints)
    }

    /// The wait ends with Meslo, so nothing about the font changes: the pane must ask all the same.
    func testAPaneClaimsWhenTheFontIsMissing() async throws {
        let host = try await launch(finds: false) { $0.held = false }
        XCTAssertNil(host.face)
    }

    func testAPaneClaimsWhenTheWaitRunsOut() async throws {
        let host = try await launch(finds: true, wait: .seconds(1)) { _ in }
        XCTAssertNil(host.face, "Meslo until the font is found")
    }

    func testAChangeOfFontAndSizeClaimsOnce() async throws {
        let face = try menloFace(), (host, transport) = pane()
        let first = await eventually { self.resizes(transport).count == 1 }
        XCTAssertTrue(first)
        host.setFont(face: face, size: 15)
        host.setFont(face: face, size: 15)
        host.layoutIfNeeded()
        let second = await eventually { self.resizes(transport).count == 2 }
        XCTAssertTrue(second)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(resizes(transport).count, 2)
        XCTAssertEqual(resizes(transport).last, grid(host))
        host.stream.stop()
        host.removeFromSuperview()
    }
}
