import Metal
import XCTest
@testable import Pteron
@testable import RexKit

/// A pane's saved text (`GhosttyCore.savedText`), the view that shows it (`SavedPaneView`), and
/// what a host says of its screen's age.
@MainActor
final class SavedPaneTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    private func core(_ text: String, cols: Int = 20, rows: Int = 6) -> GhosttyCore {
        let core = GhosttyCore(cols: cols, rows: rows)
        core.feed(Array(text.utf8))
        core.sync()
        return core
    }

    /// `saved` in a terminal of its own, then at another grid if one is given.
    private func replayed(_ saved: GhosttyCore.SavedText, cols: Int? = nil, rows: Int? = nil) -> GhosttyCore {
        let out = core(saved.text, cols: saved.cols, rows: saved.rows)
        if cols != nil || rows != nil {
            out.resize(cols: cols ?? saved.cols, rows: rows ?? saved.rows, cellWidthPx: 10, cellHeightPx: 20)
            out.sync()
        }
        return out
    }

    private func screen(_ core: GhosttyCore, rows: Int) -> [String] {
        (0..<rows).map { core.rowText($0).trimmingCharacters(in: .whitespaces) }
    }

    // MARK: The text

    func testAReplayShowsTheSameScreenWithItsBlankRows() throws {
        let source = core("\u{1b}[31mred\u{1b}[0m\r\n\r\n  indented\r\n$ ")
        let saved = try XCTUnwrap(source.savedText())
        XCTAssertEqual([saved.cols, saved.rows], [20, 6], "the grid it was read from")
        let copy = replayed(saved)
        XCTAssertEqual(screen(copy, rows: 6), screen(source, rows: 6))
        XCTAssertEqual(copy.scrollbackRows, 0, "nothing scrolled away")
        XCTAssertEqual(copy.cursorPosition.y, source.cursorPosition.y)
    }

    func testAShorterGridKeepsTheTextInViewAndNotTheBlankRowsUnderIt() throws {
        let saved = try XCTUnwrap(core("one\r\ntwo\r\n$ ", rows: 20).savedText())
        XCTAssertEqual(screen(replayed(saved, rows: 5), rows: 3), ["one", "two", "$"])
    }

    /// Hazard: Copy puts Returns into a command.
    func testACommandOverThreeRowsIsCopiedAsOneLineAtAnyWidth() throws {
        let command = "echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let saved = try XCTUnwrap(core("$ " + command).savedText())
        for cols in [20, 13, 80] {
            let copy = replayed(saved, cols: cols)
            XCTAssertTrue(copy.selectAll())
            XCTAssertEqual(copy.selectedText, "$ " + command, "at \(cols) columns")
        }
    }

    func testItTakesTheLastRowsAndTheScreen() throws {
        let source = core((1...900).map { "line \($0)" }.joined(separator: "\r\n"))
        let copy = replayed(try XCTUnwrap(source.savedText()))
        XCTAssertEqual(copy.scrollbackRows, GhosttyCore.savedRows - 6)
        XCTAssertEqual(copy.rowText(5).trimmingCharacters(in: .whitespaces), "line 900")
    }

    func testTooMuchTextIsHalvedThenTheScreenThenNothing() throws {
        let source = core((1...900).map { "line \($0)" }.joined(separator: "\r\n"))
        let whole = try XCTUnwrap(source.savedText(rows: 400, maxBytes: .max)).text.utf8.count
        XCTAssertEqual(replayed(try XCTUnwrap(source.savedText(rows: 400, maxBytes: whole - 1))).scrollbackRows, 200 - 6)
        XCTAssertEqual(replayed(try XCTUnwrap(source.savedText(rows: 400, maxBytes: 200))).scrollbackRows, 0)
        XCTAssertNil(source.savedText(rows: 400, maxBytes: 10))
    }

    func testAFullScreenProgramIsSavedAsItStands() throws {
        let source = core("shell\r\n\u{1b}[?1049h\u{1b}[H" + (1...6).map { "row \($0)" }.joined(separator: "\r\n"))
        let copy = replayed(try XCTUnwrap(source.savedText()))
        XCTAssertEqual(screen(copy, rows: 6), (1...6).map { "row \($0)" })
    }

    // MARK: The same pixels

    private func pixels(_ core: GhosttyCore, _ atlas: GhosttyGlyphAtlas, cols: Int, rows: Int) throws -> [UInt8] {
        let metal = try XCTUnwrap(GhosttyMetal.shared)
        let width = cols * atlas.metrics.cellWidth, height = rows * atlas.metrics.cellHeight
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        let texture = try XCTUnwrap(metal.device.makeTexture(descriptor: d))
        XCTAssertTrue(GhosttyRenderer(core: core, atlas: atlas).renderOffscreen(into: texture))
        var out = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&out, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return out
    }

    func testTheSavedScreenDrawsPixelForPixelAsTheLiveOne() throws {
        let source = core("\u{1b}[1;32mok\u{1b}[0m \u{1b}[48;5;60m padded \u{1b}[0m\r\n\u{1b}[4mline\u{1b}[0m 日本\r\n\r\nend\u{1b}[?25l")
        let copy = replayed(try XCTUnwrap(source.savedText()))
        copy.feed(Array("\u{1b}[?25l".utf8))
        copy.sync()
        let atlas = GhosttyGlyphAtlas(pointSize: 12, scale: 2)
        XCTAssertEqual(try pixels(copy, atlas, cols: 20, rows: 6), try pixels(source, atlas, cols: 20, rows: 6))
    }

    // MARK: The view

    private func shown(_ text: String, cols: Int = 20, rows: Int = 6, fitting: (cols: Int, rows: Int)? = nil) async -> SavedPaneView {
        let w = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { w.windowScene = scene }
        w.isHidden = false
        window = w
        let view = SavedPaneView(face: nil, fontSize: 12, theme: ThemeStore.fallback)
        view.frame = w.bounds
        w.addSubview(view)
        var drawn = false
        view.show(text: text, cols: cols, rows: rows, fitting: fitting ?? (cols, rows)) { drawn = true }
        view.layoutIfNeeded()
        let came = await eventually { drawn }
        XCTAssertTrue(came, "it says when it is drawn")
        return view
    }

    func testTheViewTakesNoKeyboardAndSelectsAndCopies() async {
        let view = await shown("hello world")
        XCTAssertFalse(view.term.canBecomeFirstResponder)
        XCTAssertNil(view.term.engineDelegate)
        XCTAssertEqual(view.menu().children.map(\.title), ["Select All"])
        var copied = ""
        view.selectionUI.copyText = { copied = $0 }
        let cell = view.term.cellSize
        view.selectionUI.selectTap(at: CGPoint(x: cell.width * 1.5, y: cell.height / 2), line: false)
        XCTAssertEqual(copied, "hello")
        XCTAssertEqual(view.menu().children.map(\.title), ["Copy", "Select All"])
    }

    func testTheViewScrollsItsOwnHistory() async {
        let view = await shown((1...60).map { "line \($0)" }.joined(separator: "\r\n"))
        view.term.scrollPage(up: true)
        let moved = await eventually { view.term.scrollSnapshot.offset < view.term.scrollSnapshot.maxRow }
        XCTAssertTrue(moved)
    }

    func testTheViewIsSizedForTheGridItFits() async {
        let view = await shown("hello world", fitting: (12, 4))
        XCTAssertEqual([view.term.cols, view.term.rows], [12, 4])
        XCTAssertEqual(view.term.frame.width, ceil(12 * view.term.cellSize.width) + 0.5)
        view.fit(cols: 8, rows: 4)
        view.term.core.sync()
        XCTAssertEqual(view.term.core.gridSize.cols, 8)
    }

    // MARK: How old the screen is

    private func host() async -> (TerminalHost, TerminalStream) {
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let stream = TerminalStream(control: control, sessionID: "s", blockID: "b")
        let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        host.streamSnapshot("a screen")
        let came = await eventually { host.hasScreen }
        XCTAssertTrue(came)
        return (host, stream)
    }

    func testAScreenIsAsOldAsTheMomentItsFenceWentUp() async throws {
        let (host, _) = await host()
        XCTAssertNil(host.lastCurrent, "now")
        host.streamFence(true, screen: true)
        let date = try XCTUnwrap(host.lastCurrent)
        host.streamFence(true, screen: true)
        XCTAssertEqual(host.lastCurrent, date, "a second fence over an old screen makes it no newer")
        host.streamFence(false, screen: true)
        XCTAssertNil(host.lastCurrent)
    }

    func testAParkedPanesScreenIsAsOldAsItsParkingAlsoOnceItIsBack() async throws {
        let (host, stream) = await host()
        stream.start()
        stream.fence.reset()
        XCTAssertNil(host.lastCurrent)
        host.park()
        let date = try XCTUnwrap(host.lastCurrent, "the fence that parking lets go says nothing")
        host.cameBackOnScreen()
        XCTAssertTrue(stream.isFenced)
        XCTAssertEqual(host.lastCurrent, date)
        host.stop()
        XCTAssertNil(host.lastCurrent)
    }

    func testAReturnFromTheBackgroundShowsTheScreenOfTheMomentItLeft() async throws {
        let (host, _) = await host()
        let center = NotificationCenter.default
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let left = Date()
        try? await Task.sleep(for: .milliseconds(50))
        // The stream looks at its socket as the app comes back, before the host has forgotten that it left.
        host.streamFence(true, screen: true)
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertLessThanOrEqual(try XCTUnwrap(host.lastCurrent), left)
    }

    func testAPaneWithNoLiveStreamHasNoLiveScreen() async {
        let (host, stream) = await host()
        XCTAssertFalse(stream.isLive)
        XCTAssertFalse(host.hasLiveScreen)
    }
}
