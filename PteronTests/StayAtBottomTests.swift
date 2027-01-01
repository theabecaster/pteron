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

    private func lines(_ range: ClosedRange<Int>, _ text: String = "line") -> String {
        range.map { "\($0) \(text)\r\n" }.joined()
    }

    private func terminal(_ count: Int, cols: Int, rows: Int, text: String) -> GhosttyTerminalView {
        let view = GhosttyTerminalView(frame: .zero, fontSize: 12, cols: cols, rows: rows)
        let cell = view.cellSize
        view.frame = CGRect(x: 0, y: 0, width: CGFloat(cols) * cell.width, height: CGFloat(rows) * cell.height)
        view.feed(text: lines(1...count, text))
        return view
    }

    /// A view in no window, whose frames the test draws by hand.
    private func make(_ count: Int = 100, cols: Int = 40, rows: Int = 20) -> GhosttyTerminalView {
        let view = terminal(count, cols: cols, rows: rows, text: "line")
        view.layoutIfNeeded()
        frame(view)
        return view
    }

    /// A view in the window, which draws itself: for what a finger does to it.
    private func live(_ count: Int = 200, text: String = "line", line: UInt = #line) async -> GhosttyTerminalView {
        let view = terminal(count, cols: 57, rows: 32, text: text)
        window.addSubview(view)
        view.layoutIfNeeded()
        await drawn(view, line: line)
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

    /// A live view has drawn all it was fed and told, and the scroll view knows of that frame.
    private func drawn(_ view: GhosttyTerminalView, line: UInt = #line) async {
        var shown = false
        view.whenParsed { view.afterNextFrame { shown = true } }
        let told = await soon {
            guard shown, !view.core.scroll.hasPending else { return false }
            let now = view.core.scroll.snapshot, state = view.scroller.state
            return state.rebase == now.rebase && state.total == now.total && state.len == now.len && state.covered == now.covered
                && state.pin == now.pin
        }
        XCTAssertTrue(told, "a frame with everything so far", line: line)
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
        for (from, to) in [(100.3, 0.0), (200, 47.3), (61.7, 0)] as [(CGFloat, CGFloat)] {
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
            view.feed(text: lines(101...130))
            frame(view)
            assertAtBottom(view, "and under output, \(from) to \(to)")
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
    /// in on the way is no scroll, whether a frame was told in between or not. With the keyboard
    /// going in between, sent on it put the view the keyboard's height up in the scrollback. The size
    /// reaches the scroll view as its superview resizes it, or is set on it (`direct`).
    func testASizeThatComesBackBeforeItIsLaidOut() {
        for (covered, height) in [(0, 2), (0, 0.5), (100.3, 2), (100.3, 0.5)] as [(CGFloat, CGFloat)] {
            for (told, direct) in [(false, false), (true, false), (false, true), (true, true)] {
                let view = make(), resized: UIView = direct ? view.scroller.surface : view, size = resized.bounds.size
                let what = "there and back over \(height), cover \(covered), told \(told), direct \(direct)"
                view.setCover(covered)
                view.layoutIfNeeded()
                frame(view)
                resized.bounds.size.height = size.height * height
                view.setCover(0)
                if told { frame(view) } else { draw(view) }
                resized.bounds.size = size
                draw(view)
                view.layoutIfNeeded()
                XCTAssertEqual(view.scroller.lastRequest, 0, "\(what): nobody scrolled")
                if told { assertAtBottom(view, "\(what), laid out") }
                frame(view)
                assertAtBottom(view, what)
                guard testRun?.totalFailureCount == 0 else { return }
            }
        }
    }

    /// The same with a finger on the pane: it stays at the newest rows, and so does the place a
    /// scroll goes on from.
    func testASizeThatComesBackUnderAFinger() async {
        let view = await live()
        let size = view.frame.size
        let finger = await putFinger(at: CGPoint(x: 100, y: 300), view.scroller)
        view.frame.size.height = size.height * 2
        view.frame.size = size
        view.layoutIfNeeded()
        XCTAssertEqual(view.scroller.surface.contentOffset.y, view.scroller.pinnedBottom, accuracy: 0.5, "laid out")
        finger.lift()
        await assertSettlesAtBottom(view, "lifted")
        XCTAssertEqual(view.scroller.lastRequest, 0, "nobody scrolled")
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

    // MARK: Nobody scrolls

    /// SplitMix64: the same steps for a seed on every run.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
    }

    private enum Happens: CaseIterable {
        case output, agent, keyboard, findBar, size, grid, fence, noFence, programHold, noProgramHold, alternate, primary, clear
        case snapshot, reset, hiddenCursor
    }

    /// The keyboard, the find bar, sizes, holds, fresh snapshots and what programs draw, in any
    /// order, each told to the main thread and laid out soon, late or never: with no scroll the view
    /// ends at the newest rows, and asks the terminal for no place.
    func testNothingButAScrollLeavesTheNewestRows() throws {
        let others = try [(40, 20, 60), (57, 32, 10), (25, 12, 200)].map { cols, rows, count in
            let core = GhosttyCore(cols: cols, rows: rows)
            core.feed(Array(lines(1...count).utf8))
            core.sync()
            return try XCTUnwrap(core.encodeSnapshot())
        }
        for seed in 1...300 as ClosedRange<UInt64> {
            var dice = Dice(state: seed)
            let view = make(Int.random(in: 1...60, using: &dice))
            let size = view.frame.size
            var steps: [Happens] = []
            for _ in 0..<25 {
                // Sizes more often: two before one layout are what UIKit answers with a scroll.
                let step = Bool.random(using: &dice) ? .size : Happens.allCases.randomElement(using: &dice)!
                steps.append(step)
                switch step {
                case .output: view.feed(text: lines(1...Int.random(in: 1...30, using: &dice)))
                case .agent: view.core.feed(agentScreen(prompt: Int.random(in: 0...11, using: &dice), rows: 12))
                case .keyboard: view.setCover([0, 61.7, 100.3, 150].randomElement(using: &dice)!)
                case .findBar: view.setFindInset([0, 52.3].randomElement(using: &dice)!)
                case .size: view.frame.size.height = size.height * [0.5, 0.7, 1, 2].randomElement(using: &dice)!
                case .grid:
                    let grid = [(40, 20), (57, 32), (25, 12), (120, 20)].randomElement(using: &dice)!
                    view.setGrid(cols: grid.0, rows: grid.1, force: false)
                case .fence: view.core.setCatchUpHold(true)
                case .noFence: view.core.setCatchUpHold(false)
                case .programHold: view.feed(text: "\u{1b}[?2026h")
                case .noProgramHold: view.feed(text: "\u{1b}[?2026l")
                case .alternate: view.feed(text: "\u{1b}[?1049h")
                case .primary: view.feed(text: "\u{1b}[?1049l")
                case .clear: view.feed(text: "\u{1b}[2J\u{1b}[3J\u{1b}[H")
                case .snapshot: view.core.restore(snapshot: others.randomElement(using: &dice)!) { _ in }
                case .reset: view.core.reset()
                case .hiddenCursor: view.feed(text: "\u{1b}[?25l")
                }
                switch Int.random(in: 0..<5, using: &dice) {
                case 0: draw(view)
                case 1: frame(view)
                case 2: view.layoutIfNeeded()
                case 3:
                    draw(view)
                    view.layoutIfNeeded()
                default: break
                }
            }
            view.core.setCatchUpHold(false)
            view.feed(text: "\u{1b}[?2026l")
            view.layoutIfNeeded()
            // The cursor is at rest in the second.
            for _ in 0..<2 { frame(view) }
            XCTAssertEqual(view.scroller.lastRequest, 0, "seed \(seed): a scroll nobody made, in \(steps)")
            assertAtBottom(view, "seed \(seed): \(steps)")
            guard testRun?.totalFailureCount == 0 else { return }
        }
    }

    // MARK: Under a finger

    private enum Touch { case rests, drags, flings }

    /// Between two moves of a finger: how fast it goes, no wait for anything.
    private func step() async { try? await Task.sleep(nanoseconds: 16_000_000) }

    /// Moves `by` points at a time, up if negative.
    private func drag(_ finger: Finger, by: CGFloat, times: Int) async {
        for _ in 0..<times {
            finger.move(by)
            await step()
        }
    }

    /// A finger that stays where it is before it lifts: without these the last moves' speed is a flick.
    private func hold(_ finger: Finger) async { await drag(finger, by: 0, times: 6) }

    /// The offset says where the terminal is, also while a finger has it.
    private func assertAgrees(_ view: GhosttyTerminalView, _ what: String, line: UInt = #line) async {
        await drawn(view, line: line)
        let s = view.core.scroll.snapshot
        XCTAssertEqual(view.scroller.surface.contentOffset.y, CGFloat(s.position + s.bounce) / view.displayScale, accuracy: 1, what, line: line)
    }

    /// The finger and its momentum are gone and a frame was drawn after them.
    private func settles(_ view: GhosttyTerminalView, line: UInt = #line) async {
        let surface = view.scroller.surface
        let still = await soon { !surface.isTracking && !surface.isDecelerating }
        XCTAssertTrue(still, "no scroll goes on", line: line)
        await drawn(view, line: line)
    }

    private func assertSettlesAtBottom(_ view: GhosttyTerminalView, _ what: String, line: UInt = #line) async {
        await settles(view, line: line)
        assertAtBottom(view, what, line: line)
    }

    /// The number of the first line that begins on the screen.
    private func topLine(_ view: GhosttyTerminalView) -> Int? {
        (0..<4).lazy.compactMap { Int(view.core.rowText($0).prefix { $0.isNumber }) }.first
    }

    /// A turn there and back makes the rows fewer, then more. Each time the rows shrink, UIKit pulls
    /// the offset up with the content under the finger, and the terminal says the same move.
    func testAFingerAtTheBottomThroughATurnAndBack() async {
        for (touch, there) in [(.rests, (74, 23)), (.drags, (251, 60)), (.flings, (74, 23))] as [(Touch, (Int, Int))] {
            let view = await live(text: String(repeating: "x", count: 90))
            let surface = view.scroller.surface, what = "\(touch) \(there)"
            let finger = await putFinger(at: CGPoint(x: 100, y: 300), view.scroller)
            if touch != .rests {
                await drag(finger, by: -10, times: 8)
                XCTAssertTrue(surface.isDragging)
            }
            if touch == .flings {
                finger.lift()
                XCTAssertTrue(surface.isDecelerating)
            }
            for (cols, rows) in [there, (57, 32)] {
                view.setGrid(cols: cols, rows: rows, force: false)
                let told = await soon { view.scroller.state.len == rows }
                XCTAssertTrue(told, "\(what) at \(cols)x\(rows)")
                if touch != .flings { await assertAgrees(view, "\(what) at \(cols)x\(rows)") }
            }
            if touch != .flings {
                await drag(finger, by: -1, times: 12)
                finger.lift()
            }
            await assertSettlesAtBottom(view, what)
            view.feed(text: lines(201...240))
            await assertSettlesAtBottom(view, "\(what), and under output")
            view.removeFromSuperview()
        }
    }

    /// A finger that scrolled up keeps the lines it scrolled to, through the same changes, and they
    /// stay after it: under output and as the keyboard comes and goes.
    func testAFingerInTheScrollbackKeepsItsPlace() async throws {
        let view = await live(text: String(repeating: "x", count: 65))
        // Far enough that the rows it stops at are in the scrollback at each size, also at the
        // size in between that the terminal goes through (the new columns with the old rows).
        let finger = await putFinger(at: CGPoint(x: 100, y: 50), view.scroller)
        await drag(finger, by: 20, times: 40)
        await drawn(view)
        XCTAssertFalse(view.core.scroll.snapshot.active)
        let read = try XCTUnwrap(topLine(view))
        func assertReads(_ what: String, line: UInt = #line) async throws {
            await assertAgrees(view, what, line: line)
            XCTAssertFalse(view.core.scroll.snapshot.active, "\(what): still in the scrollback", line: line)
            // The row on top can be the second of a wrapped line.
            XCTAssertEqual(Double(try XCTUnwrap(topLine(view))), Double(read), accuracy: 1, "\(what): the same lines", line: line)
        }
        for (cols, rows) in [(74, 23), (57, 32), (74, 23), (57, 32)] {
            view.setGrid(cols: cols, rows: rows, force: false)
            try await assertReads("\(cols)x\(rows)")
        }
        await hold(finger)
        finger.lift()
        await settles(view)
        try await assertReads("lifted")
        view.feed(text: lines(201...240))
        try await assertReads("under output")
        for cover in [200.3, 0] as [CGFloat] {
            view.setCover(cover)
            try await assertReads("covered by \(cover)")
        }
    }

    /// The keyboard comes up or goes while the pane is dragged past its end or still bounces there.
    /// `prompt`: an agent's, above more status rows than fit over the keyboard; it shows then.
    func testAFingerAtTheBottomAsTheKeyboardComesAndGoes() async {
        let cases: [(Touch, CGFloat, CGFloat, prompt: Int?)] = [
            (.drags, 0, 200.3, nil), (.drags, 200.3, 0, nil), (.flings, 0, 200.3, nil), (.flings, 200.3, 90, nil),
            (.drags, 0, 200.3, 8), (.flings, 0, 200.3, 8), (.drags, 200.3, 250.7, 8), (.flings, 200.3, 250.7, 8),
        ]
        for (touch, from, to, prompt) in cases {
            let view = await live()
            if let prompt { view.core.feed(agentScreen(prompt: prompt, rows: 32)) }
            view.setCover(from)
            await drawn(view)
            let surface = view.scroller.surface, what = "\(touch) \(from) to \(to), prompt \(prompt ?? -1)"
            // Past the rows below a prompt too, which the pin leaves covered.
            let end = CGFloat(view.scroller.state.position) / view.displayScale + from
            let finger = await putFinger(at: CGPoint(x: 100, y: 400), view.scroller)
            await drag(finger, by: -10, times: 8 + (prompt == nil ? 0 : Int(from / 10)))
            XCTAssertGreaterThan(surface.contentOffset.y, end + 1, "\(what): past the end")
            if touch == .flings { finger.lift() }
            view.setCover(to)
            let told = await soon { abs(surface.contentInset.bottom - to) <= 0.5 }
            XCTAssertTrue(told, what)
            if touch == .drags {
                await drag(finger, by: -1, times: 3)
                finger.lift()
            }
            await assertSettlesAtBottom(view, what)
            if prompt == nil {
                view.feed(text: lines(201...240))
                await assertSettlesAtBottom(view, "\(what), and under output")
            }
            view.removeFromSuperview()
        }
    }

    /// Pulled past the last row a pane with the keyboard up can show, while the program draws.
    func testARubberBandUnderOutputGoesBackToTheEnd() async {
        for (agent, touch) in [(true, .drags), (true, .flings), (false, .drags), (false, .flings)] as [(Bool, Touch)] {
            let view = await live(agent ? 200 : 3)
            let cover: CGFloat = 200.3
            if agent { view.core.feed(agentScreen(prompt: 8, rows: 32)) }
            view.setCover(cover)
            await drawn(view)
            let surface = view.scroller.surface, what = "\(agent ? "a prompt above status rows" : "a short screen"), \(touch)"
            let end = CGFloat(view.scroller.state.position) / view.displayScale + cover
            let finger = await putFinger(at: CGPoint(x: 100, y: 400), view.scroller)
            await drag(finger, by: -12, times: 25)
            let pulled = surface.contentOffset.y
            XCTAssertGreaterThan(pulled, end + 1, "\(what): past the end")
            if touch == .flings { finger.lift() }
            for i in 4...12 {
                if agent { view.core.feed(agentScreen(prompt: 8, rows: 32, tick: i)) } else { view.feed(text: lines(i...i)) }
                await step()
            }
            if touch == .drags {
                await drawn(view)
                XCTAssertEqual(surface.contentOffset.y, pulled, accuracy: 0.5, "\(what): the rows stay under the finger")
                finger.lift()
            }
            await settles(view)
            if agent {
                // The rows below the prompt are what was scrolled to: all of them, and no row off.
                XCTAssertEqual(surface.contentOffset.y, end, accuracy: 0.5, what)
                XCTAssertEqual(CGFloat(view.core.scroll.snapshot.bounce) / view.displayScale, cover, accuracy: 0.5, what)
            } else {
                view.feed(text: lines(13...13))
                await assertSettlesAtBottom(view, what)
            }
            view.removeFromSuperview()
        }
    }

    /// The same on an idle pane: nothing is written and no cursor blinks, so no later frame puts right
    /// where the scroll ended. `flings`: past the end, from where UIKit brings it back.
    func testAnIdleShortScreenPulledUpComesBack() async {
        for touch in [.drags, .flings] as [Touch] {
            let view = await live(3)
            view.feed(text: "\u{1b}[2 q")
            view.setCover(200.3)
            await drawn(view)
            let surface = view.scroller.surface
            let finger = await putFinger(at: CGPoint(x: 100, y: 400), view.scroller)
            await drag(finger, by: -12, times: touch == .drags ? 8 : 25)
            if touch == .drags { await hold(finger) }
            XCTAssertGreaterThan(surface.contentOffset.y, view.scroller.pinnedBottom + (touch == .drags ? 40 : 201), "\(touch): pulled up")
            finger.lift()
            let back = await soon {
                !surface.isTracking && !surface.isDecelerating && view.core.scroll.snapshot.bounce == 0
                    && abs(surface.contentOffset.y - view.scroller.pinnedBottom) < 0.5
            }
            XCTAssertTrue(back, "\(touch): its rows show again, at \(surface.contentOffset.y), shift \(view.core.scroll.snapshot.bounce)")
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

    private var history: String { lines(1...300, String(repeating: "x", count: 65)) }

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
        host.streamSnapshot(history)
        let hasScreen = await soon { host.hasScreen }
        XCTAssertTrue(hasScreen)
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
        await assertSettlesAtBottom(p.host.term, what, line: line)
        XCTAssertFalse(p.host.jumpButton.shown, "\(what): no button", line: line)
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
        await drawn(p.host.term)
        layOut(p, tall, rest: tall, busy: false)
        await claimed(p, upright, count: 2)
        try await answer(p, sideways, upright, owner: phone, .parts)
        await drawn(p.host.term)
        await drag(finger, by: -2, times: 1)
        finger.lift()
        await settled(p, "turned under a finger")
        p.host.stop()
    }

    /// A finger on the pane, dragged up a little: at the bottom that scrolls nowhere.
    private func press(_ p: Pane) async -> Finger {
        let finger = await putFinger(at: CGPoint(x: 100, y: 200), p.host.term.scroller)
        await drag(finger, by: -10, times: 4)
        XCTAssertTrue(p.host.term.scroller.surface.isDragging)
        return finger
    }

    private enum Return { case resumed, fresh, parked }

    /// Nobody touches it: the keyboard was up as the app left.
    func testAReturnStaysAtTheNewestRows() async throws {
        for how in [.resumed, .fresh, .parked] as [Return] { try await comesBack(how, keyboardUp: true, touched: false) }
    }

    /// A finger is on the pane as it comes back.
    func testAReturnUnderAFingerStaysAtTheNewestRows() async throws {
        for how in [.resumed, .fresh] as [Return] { try await comesBack(how, keyboardUp: false, touched: true) }
    }

    /// Away for a while: the computer takes the pane at its size, and the phone takes it back. The
    /// stream resumes or starts anew with a snapshot, or the pane was parked and resumes.
    private func comesBack(_ how: Return, keyboardUp: Bool, touched: Bool) async throws {
        let p = try await claudePane(), host = p.host
        let tall = bounds(upright, host)
        if keyboardUp {
            layOut(p, CGSize(width: tall.width, height: tall.height - 170.3), rest: tall, busy: false)
            await settled(p, "keyboard up")
        }
        if how == .parked {
            host.canPark = true
            host.leaveTiming.settle = 0
            host.removeFromSuperview()
            let parked = await soon { host.isParked }
            XCTAssertTrue(parked)
        }
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let released = await soon { p.transport.calls.contains("disown") }
        XCTAssertTrue(released, "the computer may have the pane")
        XCTAssertEqual(host.term.awayHold, how != .parked, "the frame that showed is kept")
        // A parked pane has no stream: it hears of the computer's size as it resumes.
        if how != .parked { try await answer(p, upright, desk, owner: "client:mac", .parts) }
        // The keyboard goes as the app does.
        layOut(p, tall, rest: tall, busy: true)
        host.streamFence(true, screen: true)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        if how == .parked {
            window.addSubview(host)
            XCTAssertFalse(host.isParked)
            try await answer(p, upright, desk, owner: "client:mac", .parts)
        }
        if how == .fresh { try restore(p, at: desk) }
        host.layoutIfNeeded()
        stall()
        let finger = touched ? await press(p) : nil
        await claimed(p, upright, count: 2)
        try await answer(p, desk, upright, owner: phone, .parts)
        host.streamFence(false, screen: true)
        if let finger {
            await drawn(host.term)
            await drag(finger, by: -2, times: 1)
            finger.lift()
        }
        await settled(p, "\(how), keyboard \(keyboardUp), touched \(touched)")
        host.stop()
        host.removeFromSuperview()
    }

    private enum Anew { case snapshot, text }

    /// The rows that were read are gone with the terminal they were in: the stream's new one, from a
    /// snapshot or as text, shows its newest rows above the keyboard, with no button.
    func testAStreamThatStartsAnewShowsTheNewestRows() async throws {
        for how in [.snapshot, .text] as [Anew] {
            let p = try await claudePane(), host = p.host
            let tall = bounds(upright, host)
            layOut(p, CGSize(width: tall.width, height: tall.height - 170.3), rest: tall, busy: false)
            await settled(p, "keyboard up")
            let scroller = host.term.scroller
            scroller.setOffset(scroller.pinnedBottom - 160, animated: false)
            await drawn(host.term)
            XCTAssertTrue(host.jumpButton.shown, "scrolled up among the rows the keyboard covers")
            host.streamFence(true, screen: true)
            switch how {
            case .snapshot: try restore(p, at: upright)
            case .text:
                host.streamReset(cols: upright.0, rows: upright.1)
                host.streamSnapshot(history)
            }
            host.streamFence(false, screen: true)
            await settled(p, "\(how)")
            host.stop()
            host.removeFromSuperview()
        }
    }

    /// The stream starts anew: the server's terminal, at `grid`.
    private func restore(_ p: Pane, at grid: (Int, Int)) throws {
        let server = GhosttyCore(cols: upright.0, rows: upright.1)
        server.feed(Array(history.utf8) + [UInt8](p.recording.opening))
        server.sync()
        if grid != upright {
            server.resize(cols: grid.0, rows: grid.1, cellWidthPx: 10, cellHeightPx: 20)
            for d in try p.recording.redraw(upright, grid) { server.feed([UInt8](d)) }
            server.sync()
        }
        let bytes = try XCTUnwrap(server.encodeSnapshot())
        _ = p.host.streamGhosttySnapshot(.begin)
        bytes.withUnsafeBufferPointer { _ = p.host.streamGhosttySnapshot(.bytes($0)) }
        _ = p.host.streamGhosttySnapshot(.end(complete: true))
        p.host.streamResized(cols: grid.0, rows: grid.1, owner: grid == upright ? phone : nil)
    }
}
