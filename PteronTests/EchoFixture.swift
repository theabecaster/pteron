import Foundation
import GhosttyVt
import QuartzCore
import RexKit
import Synchronization
import XCTest
@testable import Pteron

/// A recorded typing session for predicted echo (`PteronTests/Fixtures/echo`, written by
/// `scripts/record-echo-fixtures.py`): what a real shell in a pty wrote, when each key was typed, when its write
/// was answered, and the tty's (echo, canonical) state and foreground program, all on the
/// client's clock with a simulated round trip.
struct EchoFixture: Decodable {
    struct Step: Decodable {
        var t: Double
        /// One message of the data socket, in hex.
        var out: String?
        var key: UInt8?
        var back: Bool?
        /// Several characters the keyboard typed in one write, in hex.
        var edit: String?
        var boundary: Bool?
        var newLine: Bool?
        var seq: Int?
        /// The write holding input through this number was answered.
        var answered: Int?
        /// The tty's (echo, canonical) from now on, with the program in front (`fg`).
        var mode: [Bool]?
        var fg: String?
        /// A named point of the script, for a test to assert from.
        var mark: String?
        var resize: [Int]?
    }

    var name: String
    var source: String
    var cols: Int
    var rows: Int
    var rtt: Double
    var steps: [Step]

    static func load(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> EchoFixture {
        let url = try XCTUnwrap(Bundle(for: EchoPlayer.self).url(forResource: "echo-\(name)", withExtension: "json"), file: file, line: line)
        return try JSONDecoder().decode(EchoFixture.self, from: Data(contentsOf: url))
    }

    /// The same session on a link that brings one of the two later than recorded, from the first key on:
    /// the screen after the answers, or the answers after the screen. They come on two connections.
    func late(screen: Double = 0, answers: Double = 0) -> EchoFixture {
        guard let first = steps.first(where: { $0.seq != nil })?.t else { return self }
        var out = self
        for i in steps.indices where steps[i].t >= first {
            if steps[i].out != nil { out.steps[i].t += screen }
            if steps[i].answered != nil { out.steps[i].t += answers }
        }
        out.steps = out.steps.enumerated().sorted { ($0.element.t, $0.offset) < ($1.element.t, $1.offset) }.map(\.element)
        return out
    }

    static func bytes(hex: String) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            out.append(UInt8(hex[i..<j], radix: 16) ?? 0)
            i = j
        }
        return out
    }
}

/// A clock a test moves, readable from the feed queue.
final class EchoTestClock: Sendable {
    private let value = Mutex(0.0)
    var now: Double {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
    func advance(_ seconds: Double) { value.withLock { $0 += seconds } }
}

/// Plays a fixture through a real `GhosttyCore` and its predictor, as the pane's host will: keys,
/// answers and settles go to the feed queue in order with the output, an `input_mode` request is
/// answered one round trip later with the tty's state as recorded for that moment, and the
/// predictor's deadlines run every 50 ms of the fixture's time. No wall time is involved.
final class EchoPlayer {
    enum Event: Equatable {
        case output
        case typed(EchoInputKind)
        case answered
        case settled
        case modeReply
        case tick
        case resized
        case mark(String)
    }

    /// The pane right after one event, with everything parsed.
    struct Moment {
        var time: Double
        var event: Event
        /// The last mark passed, if any.
        var mark: String?
        var overlay: EchoOverlay?
        /// The number a key was typed with, or the last one an answer is for.
        var seq: Int?
    }

    let fixture: EchoFixture
    let core: GhosttyCore
    let clock = EchoTestClock()
    /// Splits every output message in two at its middle, as two messages of the data socket.
    var splitsOutput = false
    /// The generations of the `input_mode` readings asked for on the feed queue and not yet
    /// picked up.
    private final class Asked: Sendable {
        private let list = Mutex<[Int]>([])
        func add(_ generation: Int) { list.withLock { $0.append(generation) } }
        func take() -> [Int] {
            list.withLock {
                let all = $0
                $0 = []
                return all
            }
        }
    }
    private let asked = Asked()
    /// `input_mode` readings the predictor asked for.
    private(set) var modeRequests = 0
    private(set) var modeReplies: [EchoInputMode?] = []

    init(_ fixture: EchoFixture, level: EchoLevel = .slow) {
        self.fixture = fixture
        core = GhosttyCore(cols: fixture.cols, rows: fixture.rows)
        let clock = clock
        core.echo.clock = { clock.now }
        let asked = asked
        core.onEcho = { event in
            if case .inputMode(let generation) = event { asked.add(generation) }
        }
        core.setEchoLevel(level, ack: (lastSeq: 0, answeredThrough: 0, settled: true))
        core.sync()
    }

    private enum Derived {
        case settle(Double)
        case reply(Int)
    }

    /// Where the fixture's keys are typed: the field of the agent it was recorded from, or a prompt.
    lazy var place: EchoPlace = fixture.steps.lazy.compactMap(\.fg).first.flatMap(AgentKind.fromProgram).map { .field($0) } ?? .prompt

    func play(_ each: (Moment) -> Void) {
        var derived: [(time: Double, what: Derived)] = []
        var tick = 1
        var mark: String?
        var mode: EchoInputMode?
        var foreground: String?

        func after(_ event: Event, seq: Int? = nil) {
            core.sync()
            for generation in asked.take() {
                modeRequests += 1
                derived.append((clock.now + fixture.rtt, .reply(generation)))
            }
            each(Moment(time: clock.now, event: event, mark: mark, overlay: core.publishedEcho, seq: seq))
        }

        func run(until t: Double) {
            while true {
                let next = derived.enumerated().min { $0.element.time < $1.element.time }
                let tickAt = Double(tick) * 0.05
                let dueAt = min(next?.element.time ?? .infinity, tickAt)
                guard dueAt <= t else { return }
                clock.now = dueAt
                if let next, next.element.time <= tickAt {
                    derived.remove(at: next.offset)
                    switch next.element.what {
                    case .settle(let answer):
                        core.echoSettled(after: answer)
                        after(.settled)
                    case .reply(let generation):
                        modeReplies.append(mode)
                        core.echoInputMode(mode, foreground: foreground, generation: generation)
                        after(.modeReply)
                    }
                } else {
                    tick += 1
                    core.echoTick()
                    after(.tick)
                }
            }
        }

        for step in fixture.steps {
            run(until: step.t)
            clock.now = step.t
            if let m = step.mode, m.count == 2 {
                mode = EchoInputMode(echo: m[0], canonical: m[1])
                foreground = step.fg
            } else if let hex = step.out {
                let bytes = EchoFixture.bytes(hex: hex)
                if splitsOutput, bytes.count > 1 {
                    core.feed(Array(bytes[..<(bytes.count / 2)]))
                    after(.output)
                    core.feed(Array(bytes[(bytes.count / 2)...]))
                } else {
                    core.feed(bytes)
                }
                after(.output)
            } else if let seq = step.answered {
                core.echoAnswered(through: seq, at: step.t)
                derived.removeAll { if case .settle = $0.what { return true } else { return false } }
                derived.append((step.t + EchoPredictor.settle, .settle(step.t)))
                after(.answered, seq: seq)
            } else if let name = step.mark {
                mark = name
                after(.mark(name))
            } else if let size = step.resize, size.count == 2 {
                core.resize(cols: size[0], rows: size[1], cellWidthPx: 8, cellHeightPx: 16)
                after(.resized)
            } else if let seq = step.seq {
                let kind: EchoInputKind
                if let key = step.key {
                    kind = .char(key)
                } else if step.back == true {
                    kind = .backspace
                } else if let hex = step.edit {
                    kind = EchoInputClassifier.classify(edit: EchoFixture.bytes(hex: hex))
                } else {
                    // To an agent, Return is the only one with a new line that a script types.
                    kind = .boundary(newLine: step.newLine ?? false, isReturn: step.newLine ?? false)
                }
                core.echoTyped(kind, in: place, seq: seq, at: step.t)
                after(.typed(kind), seq: seq)
            }
        }
        run(until: (fixture.steps.last?.t ?? 0) + 2)
    }

    /// The character the grid shows at an active-area cell, 0 for none.
    func shown(col: Int, row: Int) -> UInt32 {
        let text = Array(core.rowText(row).unicodeScalars)
        guard col >= 0, col < text.count else { return 0 }
        return text[col].value == 0x20 ? 0 : text[col].value
    }

    var counters: EchoPredictor.Counters { core.echoCounters ?? EchoPredictor.Counters() }
}

/// What a frame drawn now would show: the rows and the terminal's cursor it latches, held ones
/// too, with the guesses that go with them.
struct EchoFrame {
    var rows: [[(scalar: UInt32, inverse: Bool)]] = []
    var cursor: EchoOverlay.Point?
    var overlay: EchoOverlay?

    init?(_ core: GhosttyCore) {
        guard let state = core.lockFrame(now: CACurrentMediaTime()) else { return nil }
        defer { core.unlockFrame() }
        overlay = core.frameEcho
        var iterator = core.rowIterator, cells = core.rowCells
        guard ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &iterator) == GHOSTTY_SUCCESS, let iterator else { return nil }
        var count: UInt16 = 0
        ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROWS, &count)
        while rows.count < Int(count), ghostty_render_state_row_iterator_next(iterator) {
            var view = GhosttyCellsView()
            guard ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS_RAW, &view) == GHOSTTY_SUCCESS, let raws = view.ptr,
                  ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cells) == GHOSTTY_SUCCESS else { return nil }
            rows.append((0..<view.len).map { x in
                var scalar: UInt32 = 0, style = GhosttyStyle()
                ghostty_cell_get(raws[x], GHOSTTY_CELL_DATA_CODEPOINT, &scalar)
                let read = ghostty_render_state_row_cells_select(cells, UInt16(x)) == GHOSTTY_SUCCESS
                    && ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style) == GHOSTTY_SUCCESS
                return (scalar == 0x20 ? 0 : scalar, read && style.flags & 1 << 4 != 0)
            })
        }
        var info = GhosttyRenderStateCursor()
        info.size = MemoryLayout<GhosttyRenderStateCursor>.size
        if ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_CURSOR, &info) == GHOSTTY_SUCCESS, info.viewport_has_value, info.visible {
            cursor = .init(col: Int(info.viewport_x), row: Int(info.viewport_y))
        }
    }

    /// Where the program's cursor stands: the terminal's, or the one cell painted inverse.
    var programCursor: EchoOverlay.Point? {
        if let cursor { return cursor }
        let painted = rows.indices.flatMap { y in rows[y].indices.filter { rows[y][$0].inverse }.map { EchoOverlay.Point(col: $0, row: y) } }
        return painted.count == 1 ? painted[0] : nil
    }

    /// The characters of a row as the user sees them, with the guesses drawn over it.
    func seen(_ y: Int) -> [UInt32] {
        var row = rows[y].map(\.scalar)
        for cell in overlay?.cells ?? [] where cell.row == y && (cell.hasGlyph || cell.mask != nil) { row[cell.col] = cell.hasGlyph ? cell.scalar : 0 }
        return row
    }

    /// The cursors the user sees: the terminal's, the cells painted inverse and not covered, and the
    /// one drawn for a program that paints its own.
    var cursors: Int {
        let painted = rows.indices.reduce(0) { sum, y in
            sum + rows[y].indices.filter { x in
                rows[y][x].inverse && !(overlay?.cells.contains { $0.row == y && $0.col == x && $0.mask != nil } ?? false)
            }.count
        }
        return (cursor == nil ? 0 : 1) + painted + (overlay?.painted == nil ? 0 : 1)
    }
}

/// Screens of the agents' main fields in 40 columns and 6 rows or more, as the programs write them:
/// one synchronized update each.
enum AgentScreens {
    static func update(_ body: String) -> String { "\u{1b}[?2026h\u{1b}[2J\u{1b}[H" + body + "\u{1b}[?2026l" }

    /// Claude Code: the terminal's cursor hidden, and an inverse blank painted where it stands.
    static func claude(_ text: String) -> String {
        let rule = String(repeating: "─", count: 40)
        return "\u{1b}[?25l" + update("\(rule)\r\n❯\u{A0}\(text)\u{1b}[7m \u{1b}[27m\r\n\(rule)\r\n  ⏵⏵ auto mode on\u{1b}[2;\(3 + text.count)H")
    }

    /// Codex: the terminal's own cursor, and the field over the pane's last three rows.
    static func codex(_ text: String, above: String = "") -> String {
        let field = text.isEmpty ? "\u{1b}[2mAsk Codex to do anything\u{1b}[22m" : text
        let end = "\u{1b}[999;1H"
        return update("\(above)\(end)\u{1b}[3A› \(field)\(end)\u{1b}[1A  gpt-5.6 default · ~/work · hi\(end)\u{1b}[3A\u{1b}[\(2 + text.count)C")
    }
}
