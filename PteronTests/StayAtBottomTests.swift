import RexKit
import XCTest
@testable import Pteron

/// A view at the newest rows stays there whatever moves under it: only a finger, a key or a jump
/// takes it into the scrollback.
@MainActor
final class StayAtBottomTests: XCTestCase {
    private var window: UIWindow!

    override func setUp() async throws {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 900, height: 900))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        window.isHidden = false
    }

    override func tearDown() async throws {
        for v in window.subviews { v.removeFromSuperview() }
        window.isHidden = true
        window = nil
    }

    /// `eventually`, until the test has failed: after that every case would wait its whole limit for
    /// a view that is not coming back.
    private func soon(_ condition: () -> Bool) async -> Bool {
        (testRun?.totalFailureCount ?? 0) > 0 ? condition() : await eventually(condition)
    }

    /// A finger on the pane, which UIKit takes for one. In the first seconds of a new simulator it
    /// takes none, so the finger is put down again until it does.
    private func putFinger(at p: CGPoint, _ scroller: GhosttyScroller, line: UInt = #line) async -> Finger {
        var finger = Finger(at: p, in: window)
        let taken = await soon {
            if scroller.surface.isTracking { return true }
            finger.lift()
            finger = Finger(at: p, in: window)
            return scroller.surface.isTracking
        }
        XCTAssertTrue(taken, "no touch to UIKit, on \(finger.path)", line: line)
        return finger
    }

    private func make(_ count: Int = 100, cols: Int = 40, rows: Int = 20, text: String = "line") -> GhosttyTerminalView {
        let view = GhosttyTerminalView(frame: .zero, fontSize: 12, cols: cols, rows: rows)
        let cell = view.cellSize
        view.frame = CGRect(x: 0, y: 0, width: CGFloat(cols) * cell.width, height: CGFloat(rows) * cell.height)
        window.addSubview(view)
        view.layoutIfNeeded()
        view.feed(text: (1...count).map { "\($0) \(text)\r\n" }.joined())
        frame(view)
        return view
    }

    /// A frame the main thread has not heard of yet.
    private func draw(_ view: GhosttyTerminalView) {
        view.core.sync()
        _ = view.renderer.frame.update(core: view.core)
    }

    private func frame(_ view: GhosttyTerminalView) {
        draw(view)
        view.scroller.apply(view.core.scroll.snapshot)
    }

    private func assertAtBottom(_ view: GhosttyTerminalView, _ what: String, line: UInt = #line) {
        let s = view.core.scroll.snapshot
        XCTAssertTrue(s.active, "\(what): at the newest rows, position \(s.position) of \(s.maxRow * s.cellHeight)", line: line)
        XCTAssertTrue(s.following, "\(what): and following them", line: line)
        XCTAssertEqual(s.fraction, 0, "\(what): no part of a row", line: line)
        XCTAssertEqual(view.scroller.surface.contentOffset.y, view.scroller.pinnedBottom, accuracy: 0.5, what, line: line)
    }

    /// The cover goes, a frame takes that, and only then does UIKit lay the scroll view out, which
    /// pulls its offset back inside the smaller room.
    func testACoverThatGoesBeforeTheScrollViewIsLaidOut() {
        for (from, to) in [(100.3, 0.0), (335, 47.3), (61.7, 0)] as [(CGFloat, CGFloat)] {
            let view = make()
            view.setCover(from)
            view.layoutIfNeeded()
            frame(view)
            assertAtBottom(view, "covered by \(from)")
            view.setCover(to)
            draw(view)
            view.scroller.surface.setNeedsLayout()
            view.layoutIfNeeded()
            frame(view)
            frame(view)
            assertAtBottom(view, "cover \(from) to \(to)")
            view.feed(text: (1...30).map { "new \($0)\r\n" }.joined())
            frame(view)
            assertAtBottom(view, "and under output, \(from) to \(to)")
            view.removeFromSuperview()
        }
    }

    func testAFindBarThatGoesBeforeTheScrollViewIsLaidOut() {
        let view = make()
        view.setFindInset(52.3)
        view.layoutIfNeeded()
        frame(view)
        view.setFindInset(0)
        draw(view)
        view.scroller.surface.setNeedsLayout()
        view.layoutIfNeeded()
        frame(view)
        frame(view)
        assertAtBottom(view, "find bar gone")
    }

    /// Two size changes before one layout: the size is the one laid out, and the offset UIKit pulled
    /// in on the way is no scroll. With the keyboard going in between, and a frame that took that,
    /// sent on it put the view the keyboard's height up in the scrollback.
    func testASizeThatComesBackBeforeItIsLaidOut() {
        for (covered, height) in [(0, 2), (0, 0.5), (100.3, 2), (100.3, 0.5)] as [(CGFloat, CGFloat)] {
            let view = make()
            let size = view.frame.size
            view.setCover(covered)
            view.layoutIfNeeded()
            frame(view)
            view.frame.size.height = size.height * height
            view.setCover(0)
            draw(view)
            view.frame.size = size
            draw(view)
            view.layoutIfNeeded()
            frame(view)
            frame(view)
            assertAtBottom(view, "there and back over \(height), cover \(covered)")
            view.removeFromSuperview()
        }
    }

    /// The rows shrink (a wider grid joins wrapped lines) and the main thread hears late.
    func testAGridChangeTheMainThreadHearsOfLate() {
        let view = make(300, cols: 20)
        let size = view.frame.size
        for (cols, rows, height) in [(80, 12, 0.6), (20, 20, 1), (251, 60, 1), (20, 20, 1)] as [(Int, Int, CGFloat)] {
            view.frame.size.height = size.height * height
            view.setGrid(cols: cols, rows: rows, force: false)
            draw(view)
            view.scroller.surface.setNeedsLayout()
            view.layoutIfNeeded()
            frame(view)
            view.layoutIfNeeded()
            frame(view)
            assertAtBottom(view, "\(cols)x\(rows)")
        }
    }

    // MARK: Under a finger

    private enum Touch { case rests, drags, flings }

    /// The offset says where the terminal is once a frame has `rows`, also while a finger has it.
    private func assertAgrees(_ view: GhosttyTerminalView, rows: Int = 32, _ what: String, line: UInt = #line) async {
        let agrees = await soon {
            let s = view.core.scroll.snapshot
            return s.len == rows && abs(view.scroller.surface.contentOffset.y - CGFloat(s.position + s.bounce) / view.displayScale) <= 1
        }
        let s = view.core.scroll.snapshot
        XCTAssertTrue(agrees, "\(what): offset \(view.scroller.surface.contentOffset.y), terminal \(s.position) + \(s.bounce) px", line: line)
    }

    /// The finger and its momentum are gone and every line is drawn: the view is at the newest rows.
    private func assertSettlesAtBottom(_ view: GhosttyTerminalView, _ what: String, line: UInt = #line) async {
        let surface = view.scroller.surface
        let still = await soon { !surface.isTracking && !surface.isDecelerating }
        XCTAssertTrue(still, line: line)
        await moment()
        _ = await soon {
            view.core.scroll.snapshot.active && abs(surface.contentOffset.y - view.scroller.pinnedBottom) <= 0.5
        }
        assertAtBottom(view, what, line: line)
    }

    private func moment(_ ms: UInt64 = 60) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

    /// A turn there and back makes the rows fewer, then more. Each time the rows shrink, UIKit pulls
    /// the offset up with the content under the finger, and the terminal says the same move.
    func testAFingerAtTheBottomThroughATurnAndBack() async {
        for (touch, there) in [(.rests, (74, 23)), (.drags, (251, 60)), (.flings, (74, 23))] as [(Touch, (Int, Int))] {
            let view = make(200, cols: 57, rows: 32, text: String(repeating: "x", count: 90))
            await moment()
            let surface = view.scroller.surface, what = "\(touch) \(there)"
            let finger = await putFinger(at: CGPoint(x: 100, y: 300), view.scroller)
            if touch != .rests {
                for _ in 0..<8 {
                    finger.move(-10)
                    await moment(16)
                }
                XCTAssertTrue(surface.isDragging)
            }
            if touch == .flings {
                finger.lift()
                XCTAssertTrue(surface.isDecelerating)
            }
            for (cols, rows) in [there, (57, 32)] {
                view.setGrid(cols: cols, rows: rows, force: false)
                await moment()
                if touch != .flings { await assertAgrees(view, rows: rows, "\(what) at \(cols)x\(rows)") }
            }
            if touch != .flings {
                for _ in 0..<12 {
                    finger.move(-1)
                    await moment(16)
                }
                finger.lift()
            }
            await assertSettlesAtBottom(view, what)
            view.feed(text: (1...40).map { "new \($0)\r\n" }.joined())
            await assertSettlesAtBottom(view, "\(what), and under output")
            view.removeFromSuperview()
        }
    }

    /// A finger that scrolled up keeps the rows it scrolled to, through the same changes.
    func testAFingerInTheScrollbackKeepsItsPlace() async {
        let view = make(200, cols: 57, rows: 32, text: String(repeating: "x", count: 65))
        await moment()
        // Far enough that the rows it stops at are in the scrollback at each size, also at the
        // size in between that the terminal goes through (the new columns with the old rows).
        let finger = await putFinger(at: CGPoint(x: 100, y: 50), view.scroller)
        for _ in 0..<40 {
            finger.move(20)
            await moment(16)
        }
        XCTAssertFalse(view.core.scroll.snapshot.active)
        for (cols, rows) in [(74, 23), (57, 32), (74, 23), (57, 32)] {
            view.setGrid(cols: cols, rows: rows, force: false)
            await assertAgrees(view, rows: rows, "\(cols)x\(rows)")
            XCTAssertFalse(view.core.scroll.snapshot.active, "\(cols)x\(rows): still in the scrollback")
        }
        finger.lift()
        await moment()
        await assertAgrees(view, "lifted")
        XCTAssertFalse(view.core.scroll.snapshot.active)
    }

    /// The keyboard comes up or goes while the pane is dragged past its end or still bounces there.
    func testAFingerAtTheBottomAsTheKeyboardComesAndGoes() async {
        let cases: [(Touch, CGFloat, CGFloat)] = [(.drags, 0, 200.3), (.drags, 200.3, 0), (.flings, 0, 200.3), (.flings, 200.3, 90)]
        for (touch, from, to) in cases {
            let view = make(200, cols: 57, rows: 32)
            view.setCover(from)
            await moment()
            let surface = view.scroller.surface, what = "\(touch) \(from) to \(to)"
            let finger = await putFinger(at: CGPoint(x: 100, y: 200), view.scroller)
            for _ in 0..<8 {
                finger.move(-10)
                await moment(16)
            }
            if touch == .flings { finger.lift() }
            view.setCover(to)
            await moment(100)
            if touch == .drags {
                finger.move(-1)
                await moment(16)
                finger.lift()
            }
            await assertSettlesAtBottom(view, what)
            XCTAssertEqual(surface.contentInset.bottom, to, accuracy: 0.5, what)
            view.feed(text: (1...40).map { "new \($0)\r\n" }.joined())
            await assertSettlesAtBottom(view, "\(what), and under output")
            view.removeFromSuperview()
        }
    }

    // MARK: Claude Code's own redraws, through the whole pane

    /// What Claude Code wrote, with an invented conversation, as it opened and after each resize.
    private struct Recording: Decodable {
        struct Redraw: Decodable {
            var from: [Int]
            var to: [Int]
            var parts: [Data]
        }
        var cols: Int
        var rows: Int
        var opening: Data
        var redraws: [Redraw]

        static func load() throws -> Recording {
            let url = try XCTUnwrap(Bundle(for: StayAtBottomTests.self).url(forResource: "claude-resize", withExtension: "json"))
            return try JSONDecoder().decode(Recording.self, from: Data(contentsOf: url))
        }

        func redraw(_ from: (Int, Int), _ to: (Int, Int)) throws -> [Data] {
            try XCTUnwrap(redraws.first { $0.from == [from.0, from.1] && $0.to == [to.0, to.1] }).parts
        }
    }

    private let phone = "client:phone"
    private let upright = (57, 32), sideways = (74, 23), desk = (251, 60)

    private struct Pane {
        let host: TerminalHost
        let transport: FakeFitTransport
        let recording: Recording
    }

    private func bounds(_ grid: (Int, Int), _ host: TerminalHost) -> CGSize {
        let cell = host.term.cellSize
        return CGSize(width: CGFloat(grid.0) * cell.width + 3, height: CGFloat(grid.1) * cell.height + 3)
    }

    private func feed(_ data: Data, _ host: TerminalHost) {
        data.withUnsafeBytes { host.streamFeed($0.bindMemory(to: UInt8.self)) }
    }

    /// A fitted pane, current, that shows Claude Code after its report, held upright.
    private func claudePane() async throws -> Pane {
        let transport = FakeFitTransport()
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let stream = TerminalStream(control: control, sessionID: "s", blockID: "b1")
        let host = TerminalHost(stream: stream, sizing: .fit, fontSize: 10, theme: ThemeStore.fallback,
                                claim: FitClaim(transport: transport, settle: { await Task.yield() }))
        host.hardwareKeyboard = { false }
        host.ownClientID = { [phone] in phone }
        host.clientGeneration = { 0 }
        host.leaveTiming.backgroundGrace = 0
        let p = Pane(host: host, transport: transport, recording: try Recording.load())
        host.frame = CGRect(origin: .zero, size: bounds(upright, host))
        host.setRestSize(host.bounds.size)
        window.addSubview(host)
        host.layoutIfNeeded()
        await claimed(p, upright, count: 1)
        host.streamResized(cols: upright.0, rows: upright.1, owner: phone)
        // A long history before it: a wider grid joins its wrapped lines, and the rows get fewer.
        host.term.feed(text: (1...300).map { "\($0) \(String(repeating: "x", count: 65))\r\n" }.joined())
        feed(p.recording.opening, host)
        host.streamFence(false, screen: true)
        await settled(p, "opened")
        return p
    }

    private func claimed(_ p: Pane, _ grid: (Int, Int), count: Int, line: UInt = #line) async {
        let asked = await soon { p.transport.calls.filter { $0 == "resize \(grid.0)x\(grid.1)" }.count >= count }
        XCTAssertTrue(asked, "asks for \(grid)", line: line)
    }

    /// Lays the pane out anew. `busy`: the main thread has more to lay out in the same turn, so
    /// frames are drawn in between.
    private func layOut(_ p: Pane, _ size: CGSize, rest: CGSize, busy: Bool) {
        p.host.setRestSize(rest)
        p.host.frame = CGRect(origin: .zero, size: size)
        p.host.layoutIfNeeded()
        if busy { stall() }
    }

    /// The main thread is busy while the render thread draws.
    private func stall() { Thread.sleep(forTimeInterval: 0.06) }

    /// Everything parsed, drawn and told: at the newest rows, with no button.
    private func settled(_ p: Pane, _ what: String, line: UInt = #line) async {
        let host = p.host
        var parsed = false
        host.term.whenParsed { parsed = true }
        _ = await soon { parsed }
        let surface = host.term.scroller.surface
        _ = await soon { !surface.isDecelerating }
        await moment(150)
        _ = await soon {
            host.term.core.scroll.snapshot.active && !host.jumpButton.shown
                && abs(surface.contentOffset.y - host.term.scroller.pinnedBottom) <= 0.5
        }
        let s = host.term.core.scroll.snapshot
        XCTAssertTrue(s.active, "\(what): at the newest rows, not \(s.maxRow * s.cellHeight - s.position) px above them", line: line)
        XCTAssertTrue(s.following, "\(what): following", line: line)
        XCTAssertEqual(surface.contentOffset.y, host.term.scroller.pinnedBottom, accuracy: 0.5, what, line: line)
        XCTAssertFalse(host.jumpButton.shown, "\(what): no button", line: line)
    }

    private enum Order { case whole, parts, beforeTheResize }

    /// The server's answer to a resize: the size in the stream, and what the program drew for it.
    private func answer(_ p: Pane, _ from: (Int, Int), _ to: (Int, Int), owner: String, _ order: Order) async throws {
        let parts = try p.recording.redraw(from, to)
        if order == .beforeTheResize { for d in parts { feed(d, p.host) } }
        p.host.streamResized(cols: to.0, rows: to.1, owner: owner)
        switch order {
        case .whole: for d in parts { feed(d, p.host) }
        case .parts:
            for d in parts {
                try await Task.sleep(nanoseconds: 9_000_000)
                feed(d, p.host)
            }
        case .beforeTheResize: break
        }
    }

    func testATurnAndBackStaysAtTheNewestRows() async throws {
        for (order, busy) in [(.whole, false), (.parts, true), (.beforeTheResize, true)] as [(Order, Bool)] {
            let p = try await claudePane()
            let tall = bounds(upright, p.host), wide = bounds(sideways, p.host)
            layOut(p, wide, rest: wide, busy: busy)
            await claimed(p, sideways, count: 1)
            try await answer(p, upright, sideways, owner: phone, order)
            await settled(p, "sideways \(order) busy \(busy)")
            layOut(p, tall, rest: tall, busy: busy)
            await claimed(p, upright, count: 2)
            try await answer(p, sideways, upright, owner: phone, order)
            await settled(p, "upright again \(order) busy \(busy)")
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    /// The keyboard is up as the phone is turned, and goes at some point on the way.
    func testATurnWithTheKeyboardUpStaysAtTheNewestRows() async throws {
        for goes in 0...3 {
            let p = try await claudePane()
            let tall = bounds(upright, p.host), wide = bounds(sideways, p.host), keyboard: CGFloat = 170.3
            func less(_ s: CGSize) -> CGSize { CGSize(width: s.width, height: s.height - keyboard) }
            layOut(p, less(tall), rest: tall, busy: true)
            await settled(p, "keyboard up")
            if goes == 0 { layOut(p, tall, rest: tall, busy: true) }
            layOut(p, goes <= 1 ? wide : less(wide), rest: wide, busy: true)
            await claimed(p, sideways, count: 1)
            if goes == 2 { layOut(p, wide, rest: wide, busy: true) }
            try await answer(p, upright, sideways, owner: phone, .parts)
            layOut(p, goes <= 2 ? tall : less(tall), rest: tall, busy: true)
            await claimed(p, upright, count: 2)
            try await answer(p, sideways, upright, owner: phone, .parts)
            layOut(p, tall, rest: tall, busy: true)
            await settled(p, "keyboard goes at \(goes)")
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    /// A hand that holds the phone rests on the pane, and moves a little, as the phone is turned.
    func testATurnWithAFingerOnThePane() async throws {
        let p = try await claudePane()
        let tall = bounds(upright, p.host), wide = bounds(sideways, p.host)
        let finger = await press(p)
        layOut(p, wide, rest: wide, busy: false)
        await claimed(p, sideways, count: 1)
        try await answer(p, upright, sideways, owner: phone, .parts)
        await moment()
        layOut(p, tall, rest: tall, busy: false)
        await claimed(p, upright, count: 2)
        try await answer(p, sideways, upright, owner: phone, .parts)
        await moment()
        finger.move(-2)
        await moment()
        finger.lift()
        await settled(p, "turned under a finger")
        p.host.stop()
    }

    /// A finger on the pane, dragged up a little: at the bottom that scrolls nowhere.
    private func press(_ p: Pane) async -> Finger {
        let finger = await putFinger(at: CGPoint(x: 100, y: 200), p.host.term.scroller)
        for _ in 0..<4 {
            finger.move(-10)
            await moment(16)
        }
        XCTAssertTrue(p.host.term.scroller.surface.isDragging)
        return finger
    }

    private enum Return { case resumed, fresh, parked }

    /// Away for a while: the computer takes the pane at its size, and the phone takes it back. The
    /// stream resumes, starts anew with a snapshot, or the pane was parked too. The keyboard was up
    /// as the app left, or a finger is on the pane as it comes back.
    func testAReturnStaysAtTheNewestRows() async throws {
        let cases: [(Return, Bool, Bool)] = [
            (.resumed, false, true), (.resumed, true, false), (.fresh, false, true), (.parked, true, false),
        ]
        for (how, keyboardUp, touched) in cases {
            let p = try await claudePane()
            let tall = bounds(upright, p.host)
            if keyboardUp {
                layOut(p, CGSize(width: tall.width, height: tall.height - 170.3), rest: tall, busy: false)
                await settled(p, "keyboard up")
            }
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            let released = await soon { p.transport.calls.contains("disown") }
            XCTAssertTrue(released, "the computer may have the pane")
            if how == .parked { p.host.removeFromSuperview() }
            try await answer(p, upright, desk, owner: "client:mac", .parts)
            // The keyboard goes as the app does.
            layOut(p, tall, rest: tall, busy: true)
            p.host.streamFence(true, screen: true)
            NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
            if how == .parked { window.addSubview(p.host) }
            if how == .fresh { try restore(p) }
            p.host.layoutIfNeeded()
            stall()
            let finger = touched ? await press(p) : nil
            await claimed(p, upright, count: 2)
            try await answer(p, desk, upright, owner: phone, .parts)
            p.host.streamFence(false, screen: true)
            if let finger {
                await moment()
                finger.move(-2)
                await moment()
                finger.lift()
            }
            await settled(p, "\(how), keyboard \(keyboardUp), touched \(touched)")
            p.host.stop()
            p.host.removeFromSuperview()
        }
    }

    /// The stream starts anew: the server's terminal, at the computer's size.
    private func restore(_ p: Pane) throws {
        let server = GhosttyCore(cols: upright.0, rows: upright.1)
        server.feed([UInt8](p.recording.opening))
        server.sync()
        server.resize(cols: desk.0, rows: desk.1, cellWidthPx: 10, cellHeightPx: 20)
        for d in try p.recording.redraw(upright, desk) { server.feed([UInt8](d)) }
        server.sync()
        let bytes = try XCTUnwrap(server.encodeSnapshot())
        _ = p.host.streamGhosttySnapshot(.begin)
        bytes.withUnsafeBufferPointer { _ = p.host.streamGhosttySnapshot(.bytes($0)) }
        _ = p.host.streamGhosttySnapshot(.end(complete: true))
        p.host.streamResized(cols: desk.0, rows: desk.1, owner: nil)
    }
}
