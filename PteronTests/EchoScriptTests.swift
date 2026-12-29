import GhosttyVt
import RexKit
import Synchronization
import XCTest
@testable import Pteron

/// Predicted echo against what real shells and agents wrote: recorded sessions played through the real
/// `GhosttyCore`, its `GhosttyEchoGrid` and the predictor on the feed queue. Nothing here draws;
/// the overlay the core publishes is what a frame would latch.
final class EchoScriptTests: XCTestCase {
    /// What one play showed.
    private struct Run {
        var moments: [EchoPlayer.Moment] = []
        var counters = EchoPredictor.Counters()
        var modeRequests = 0
        var modeReplies: [EchoInputMode?] = []
        /// Overlay cells seen at any moment, by mark (nil before the first).
        func cells(after mark: String) -> Int {
            guard let from = moments.firstIndex(where: { $0.event == .mark(mark) }) else { return -1 }
            return moments[from...].reduce(0) { $0 + ($1.overlay?.cells.count ?? 0) }
        }
        func overlays(after mark: String) -> Int {
            guard let from = moments.firstIndex(where: { $0.event == .mark(mark) }) else { return -1 }
            return moments[from...].filter { $0.overlay != nil }.count
        }
        var everDrew: Bool { moments.contains { !($0.overlay?.cells.isEmpty ?? true) } }
    }

    /// Plays `name` and checks, at every moment, what must hold for every session:
    /// - a guessed glyph without a mask sits on a blank cell (no frame can show a guess over the
    ///   server's text);
    /// - no guess, mask or predicted cursor is outside the grid, and none in the last column.
    private func play(_ name: String, level: EchoLevel = .slow, split: Bool = false,
                      file: StaticString = #filePath, line: UInt = #line) throws -> Run {
        let fixture = try EchoFixture.load(name, file: file, line: line)
        let player = EchoPlayer(fixture, level: level)
        player.splitsOutput = split
        var run = Run()
        var cols = fixture.cols, rows = fixture.rows
        var trace: [String] = []
        player.play { m in
            run.moments.append(m)
            if case .resized = m.event, let size = fixture.steps.first(where: { $0.resize != nil })?.resize {
                cols = size[0]
                rows = size[1]
            }
            guard let overlay = m.overlay else { return }
            for cell in overlay.cells {
                XCTAssertTrue(cell.col >= 0 && cell.col < cols - 1 && cell.row >= 0 && cell.row < rows,
                              "\(name) at \(m.time): a guess at \(cell.col),\(cell.row) is outside a \(cols)x\(rows) grid or in its last column", file: file, line: line)
                if cell.hasGlyph, cell.mask == nil {
                    let have = player.shown(col: cell.col, row: cell.row)
                    XCTAssertEqual(have, 0, "\(name) at \(m.time): a guess is drawn over the server's text at column \(cell.col)", file: file, line: line)
                }
            }
            if let c = overlay.cursor {
                XCTAssertTrue(c.col >= 0 && c.col < cols && c.row >= 0 && c.row < rows, "\(name) at \(m.time): the predicted cursor is outside the grid", file: file, line: line)
            }
            if Self.traces {
                let text = String(String.UnicodeScalarView(overlay.cells.map { Unicode.Scalar($0.scalar > 0x20 ? $0.scalar : ($0.mask != nil ? 0x23 : 0x5f)) ?? "?" }))
                trace.append("\(String(format: "%.3f", m.time)) \(m.event) [\(text)] at \(overlay.cells.first?.col ?? -1)")
            }
        }
        run.counters = player.counters
        run.modeRequests = player.modeRequests
        run.modeReplies = player.modeReplies
        if Self.traces {
            print("ECHOTRACE \(name) split=\(split) counters=\(run.counters) requests=\(run.modeRequests) replies=\(run.modeReplies)")
            for t in trace { print("ECHOTRACE   \(t)") }
        }
        return run
    }

    /// `TEST_RUNNER_ECHO_TRACE=1` prints every moment that drew something.
    private static let traces = ProcessInfo.processInfo.environment["ECHO_TRACE"] != nil

    // MARK: Never at a no-echo prompt

    func testReadSilentNeverDraws() throws {
        for name in ["read-s", "read-s-133"] {
            let run = try play(name)
            XCTAssertEqual(run.overlays(after: "secret"), 0, "\(name): nothing is drawn while the shell reads with echo off")
            XCTAssertTrue(run.everDrew, "\(name): the command line before it was predicted, so the gate is alive")
            XCTAssertEqual(run.counters.mismatched, 0, name)
            XCTAssertEqual(run.counters.vanished, 0, name)
        }
    }

    /// A stand-in for sudo: a second of cooked tty with another program in front, then a prompt
    /// and a read with echo off, with the word typed ahead across that moment.
    func testAPasswordTypedAheadNeverDraws() throws {
        for name in ["password-typeahead", "password-typeahead-133"] {
            for split in [false, true] {
                let run = try play(name, split: split)
                XCTAssertEqual(run.overlays(after: "secret"), 0, "\(name) split=\(split): no letter of the word is ever drawn")
                XCTAssertTrue(run.everDrew, name)
                XCTAssertEqual(run.counters.vanished, 0, name)
            }
        }
        // Without OSC 133 the reading came back while echo was still on, with `sleep` in front:
        // an echoing tty proves nothing.
        let run = try play("password-typeahead")
        XCTAssertTrue(run.modeReplies.contains(EchoInputMode(echo: true, canonical: true)), "the fixture has the reading that must not count")
    }

    /// The worst case: the shell itself is in front with the tty cooked, a key typed ahead
    /// echoes and a reading says (echo, canonical), and then echo goes off with no output and no
    /// key of the user's to say so.
    func testEchoThatGoesOffSilentlyNeverDraws() throws {
        let run = try play("silent-read-s")
        XCTAssertTrue(run.modeReplies.contains(EchoInputMode(echo: true, canonical: true)), "the fixture has the reading that must not count")
        XCTAssertEqual(run.overlays(after: "secret"), 0, "no key typed after Enter is drawn: it may be the secret")
        XCTAssertEqual(run.counters.vanished, 0)
    }

    // MARK: Not in a full-screen program

    func testNothingIsPredictedInVim() throws {
        let run = try play("vim")
        let from = try XCTUnwrap(run.moments.firstIndex { $0.event == .mark("screen") })
        let to = try XCTUnwrap(run.moments.firstIndex { $0.event == .mark("back") })
        XCTAssertEqual(run.moments[from..<to].filter { $0.overlay != nil }.count, 0, "nothing is drawn while vim has the screen")
        XCTAssertGreaterThan(run.cells(after: "back"), 0, "and the prompt after it is predicted again")
        XCTAssertEqual(run.counters.mismatched, 0)
        XCTAssertEqual(run.counters.vanished, 0)
    }

    // MARK: At the prompt

    /// The floor: at a prompt, most printable keys that are not the first of their epoch are
    /// drawn as guesses, on each of the two ways the prompt state opens.
    func testTypingAtThePromptIsPredictedOnBothPaths() throws {
        for (name, requests) in [("zsh-typing", true), ("zsh-typing-133", false)] {
            let run = try play(name)
            XCTAssertEqual(run.counters.mismatched, 0, name)
            XCTAssertEqual(run.counters.vanished, 0, name)
            XCTAssertEqual(run.counters.capped, 0, name)
            // 19 printable keys follow the two that start their epochs ("cho hello world", "s -d /").
            XCTAssertGreaterThanOrEqual(run.counters.drawn, 17, "\(name): at least 90% of 19")
            XCTAssertEqual(run.modeRequests > 0, requests, "\(name): input_mode is read only without OSC 133")
        }
    }

    func testATypoFixedWithBackspaceIsNeverAMismatch() throws {
        for split in [false, true] {
            let run = try play("typo", split: split)
            XCTAssertEqual(run.counters.mismatched, 0, "split=\(split)")
            XCTAssertEqual(run.counters.vanished, 0, "split=\(split)")
            XCTAssertGreaterThan(run.counters.drawn, 10, "split=\(split)")
            XCTAssertTrue(run.moments.contains { $0.overlay?.cells.contains { $0.mask != nil } ?? false },
                          "a character under a pending Backspace is masked")
        }
    }

    /// Every echo arrives 900 ms after the link alone would bring it: a guess stays until its
    /// echo, and nothing is taken back.
    func testALateEchoKeepsItsGuess() throws {
        let fixture = try EchoFixture.load("late-echo")
        let player = EchoPlayer(fixture)
        // Each guessed character, from the moment it is drawn, is on screen at every moment
        // until the line ends: as a guess, or as the server's text.
        var drawn: [Int: UInt32] = [:]
        var row = 0
        player.play { m in
            for (col, scalar) in drawn {
                let guessed = m.overlay?.cells.contains { $0.col == col && $0.scalar == scalar } ?? false
                XCTAssertTrue(guessed || player.shown(col: col, row: row) == scalar,
                              "at \(m.time) column \(col) shows neither the guess nor the server's character")
            }
            for cell in m.overlay?.cells ?? [] where cell.hasGlyph {
                drawn[cell.col] = cell.scalar
                row = cell.row
            }
        }
        // "cho l" is guessed; the keys typed 300 ms after the first unconfirmed guess's answer
        // wait for it, so no new guess is stacked on an unproven one.
        XCTAssertGreaterThanOrEqual(drawn.count, 4)
        XCTAssertEqual(player.counters.mismatched, 0)
        XCTAssertEqual(player.counters.vanished, 0)
        XCTAssertEqual(player.counters.capped, 0)
    }

    /// A two-line prompt redrawn every second while the line is typed (`zle reset-prompt`): the
    /// cursor goes up a row and comes back, in one message or across two.
    func testAPromptRedrawIsNotAMismatch() throws {
        for split in [false, true] {
            let run = try play("prompt-redraw", split: split)
            XCTAssertEqual(run.counters.mismatched, 0, "split=\(split)")
            XCTAssertEqual(run.counters.vanished, 0, "split=\(split)")
            XCTAssertGreaterThan(run.counters.drawn, 10, "split=\(split)")
        }
    }

    func testARightPromptIsNeverDrawnOver() throws {
        let run = try play("right-prompt")
        XCTAssertEqual(run.counters.mismatched, 0)
        XCTAssertEqual(run.counters.vanished, 0)
        XCTAssertGreaterThan(run.counters.drawn, 10)
        // The right prompt starts at column 37 of 40: no guess within a cell of it while it shows.
        XCTAssertFalse(run.moments.contains { $0.overlay?.cells.contains { $0.col >= 36 } ?? false })
    }

    func testALineThatWrapsEndsItsGuessesBeforeTheLastColumn() throws {
        let run = try play("wrap")
        XCTAssertEqual(run.counters.mismatched, 0)
        XCTAssertEqual(run.counters.vanished, 0)
        XCTAssertGreaterThan(run.counters.drawn, 10)
        XCTAssertFalse(run.moments.contains { $0.overlay?.cells.contains { $0.col >= 29 || $0.row != 0 } ?? false },
                       "no guess in the last column of 30, and none on the wrapped row")
    }

    func testAResizeTakesEveryGuessAtOnce() throws {
        let run = try play("resize")
        let at = try XCTUnwrap(run.moments.firstIndex { $0.event == .resized })
        XCTAssertNotNil(run.moments[at - 1].overlay, "guesses were pending when the pane was resized")
        XCTAssertNil(run.moments[at].overlay, "and none is left with the new grid")
        XCTAssertEqual(run.counters.mismatched, 0)
        XCTAssertEqual(run.counters.vanished, 0)
        XCTAssertGreaterThan(run.moments[(at + 1)...].reduce(0) { $0 + ($1.overlay?.cells.count ?? 0) }, 0, "typing after it is predicted again")
    }

    // MARK: In an agent's field

    /// The keys the design allows a guess for (docs/terminal.md, Predicted echo), counted from the
    /// recording and what the program shows, without the predictor: every key of a line but the ones that
    /// prove it, up to two cells before the row's end.
    private struct AllowedKeys {
        let cols: Int
        /// The numbers of the keys that may be drawn, as many times as each stands for keys.
        private(set) var keys: [Int: Int] = [:]
        private var line: (start: Int, cursor: Int)?
        /// What the keys of the last line made of it, from its start.
        private var text: (start: Int, typed: [UInt32]) = (0, [])
        /// The same after each of its keys, with when it was typed and answered.
        private var made: [(typed: [UInt32], seq: Int, at: Double, answered: Double?)] = []
        /// How many of `made` the program has shown.
        private var shown = 0
        private var answered = (through: 0, at: -1.0)
        /// Keys that are in no line: the character, nil for anything else, and when each was answered.
        private var owed: [(letter: UInt32?, seq: Int, at: Double?)] = []
        /// The last key, when it was a character.
        private var last: UInt32?
        /// A Return on a field with text, and no key but letters before it in `owed`.
        private var returned: Int?
        var count: Int { keys.values.reduce(0, +) }

        init(cols: Int) { self.cols = cols }

        /// `row` has just what was typed on the line, up to `col`.
        func isTyped(_ row: ArraySlice<UInt32>, through col: Int) -> Bool {
            col >= text.start && row.dropFirst(text.start).enumerated().allSatisfy { $1 == (text.typed.indices.contains($0) ? text.typed[$0] : 0) }
        }

        /// What the user sees of the line, guesses and program's text together, is what the keys typed so far
        /// made of it. An older state of it only while the key after it is held back: typed `overdue` after
        /// the answer to a key that the program still hasn't shown. Then the program may be ahead, where
        /// nothing is drawn.
        func explains(_ frame: EchoFrame) -> Bool {
            guard let overlay = frame.overlay, let row = overlay.cells.first?.row ?? overlay.cursor?.row else { return true }
            let seen = frame.seen(row).dropFirst(text.start), drawn = Set(overlay.cells.map(\.col))
            let width = max(made.map(\.typed.count).max() ?? 0, (overlay.cells.filter(\.hasGlyph).map(\.col).max() ?? 0) + 1 - text.start)
            func at(_ n: Int, _ i: Int) -> UInt32 { made[n].typed.indices.contains(i) ? made[n].typed[i] : 0 }
            return made.indices.contains { n in
                guard n == made.count - 1 || made[min(shown, n + 1)..<(n + 1)].contains(where: { $0.answered.map { $0 + EchoPredictor.overdue <= made[n + 1].at } ?? false })
                else { return false }
                return seen.prefix(width).enumerated().allSatisfy { i, have in
                    have == at(n, i) || !drawn.contains(text.start + i) && made.indices[(n + 1)...].contains { have == at($0, i) }
                }
            }
        }

        /// What the program shows of the line now: the first state that looks so, as a letter and its
        /// Backspace leave nothing to see.
        mutating func look(_ frame: EchoFrame) {
            guard let at = frame.programCursor, at.col >= text.start else { return }
            let row = frame.rows[at.row].map(\.scalar)
            shown = made.indices.dropFirst(max(0, shown - 1)).first {
                text.start + made[$0].typed.count == at.col && row[text.start..<at.col].elementsEqual(made[$0].typed)
            }.map { $0 + 1 } ?? shown
        }

        /// The column of the character typed last, while its line goes on.
        var end: Int? { line.map { $0.cursor - 1 } }

        mutating func see(_ m: EchoPlayer.Moment, before frame: EchoFrame?) {
            guard let seq = m.seq else { return }
            guard case .typed(let kind) = m.event else {
                for i in owed.indices where owed[i].at == nil && owed[i].seq <= seq { owed[i].at = m.time }
                for i in made.indices where made[i].seq <= seq && made[i].answered == nil { made[i].answered = m.time }
                answered = (seq, m.time)
                return
            }
            func mayShow(_ answered: Double?) -> Bool { answered.map { m.time - $0 < EchoPredictor.memory } ?? true }
            let backspaces: Int, typed: [UInt8]
            switch kind {
            case .char(let b): (backspaces, typed) = (0, [b])
            case .backspace: (backspaces, typed) = (1, [])
            case .edit(let n, let t): (backspaces, typed) = (n, Array(t))
            case .focus: return line = nil
            case .boundary(_, let isReturn):
                let isClean = !owed.contains { $0.letter == nil && mayShow($0.at) }
                returned = isReturn && isClean && frame.map { !Self.isEmpty($0) } ?? false ? seq : nil
                owed.append((nil, seq, nil))
                last = nil
                return line = nil
            }
            let text = typed.count, seen = typed.map { $0 == 0x20 ? 0 : UInt32($0) }
            if let through = returned, answered.through >= through, let frame, Self.isEmpty(frame) {
                owed.removeAll { $0.seq <= through }
                returned = nil
            }
            let isOwed = owed.contains { ($0.letter == nil || $0.letter == seen.first) && mayShow($0.at) }
            let last = last
            self.last = seen.last
            var placed = false
            defer { if !placed { owed += Array(repeating: (nil, seq, nil), count: backspaces) + seen.map { ($0, seq, nil) } } }
            if let (start, cursor) = line {
                let left = cursor - backspaces, end = left + text
                guard left > start || left == start && text == 0, text == 0 || end <= cols - 2 else { return line = nil }
                keys[seq] = backspaces + text
                self.text.typed = self.text.typed.dropLast(backspaces) + seen
                made.append((self.text.typed, seq, m.time, nil))
                placed = true
                line = end == start ? nil : (start, end)
                return
            }
            guard backspaces == 0, let first = typed.first, answered.through >= seq - 1, answered.at + EchoPredictor.settle <= m.time, !isOwed,
                  let before = frame, let at = before.programCursor, at.col + text <= cols - 2,
                  last == nil || at.col > 0 && before.rows[at.row][at.col - 1].scalar == last else { return }
            let field = EchoScriptTests.field(before)
            guard field.contains(at.row), let top = before.rows.indices.contains(field.lowerBound) ? before.rows[field.lowerBound] : nil else { return }
            let opening = at == .init(col: 2, row: field.lowerBound) ? UInt32(first) : top[2].scalar
            guard !"/!#?".unicodeScalars.contains(where: { $0.value == opening }) else { return }
            placed = true
            line = (at.col, at.col + text)
            self.text = (at.col, seen)
            made = [(seen, seq, m.time, nil)]
            shown = 0
        }

        /// The cursor stands at the start of the field.
        private static func isEmpty(_ frame: EchoFrame) -> Bool {
            frame.programCursor == .init(col: 2, row: EchoScriptTests.field(frame).lowerBound)
        }
    }

    /// The check itself: a guess is what is typed by now, not what a correction took back.
    func testAGuessOfTheTextBeforeACorrectionIsNotWhatWasTyped() throws {
        let core = GhosttyCore(cols: 40, rows: 6)
        core.setEchoLevel(.slow, ack: (lastSeq: 0, answeredThrough: 0, settled: true))
        core.feed(Array(AgentScreens.codex("").utf8))
        core.sync()
        let frame = try XCTUnwrap(EchoFrame(core))
        var allowed = AllowedKeys(cols: 40), seq = 0
        func type(_ kind: EchoInputKind, at time: Double) {
            seq += 1
            allowed.see(.init(time: time, event: .typed(kind), seq: seq), before: frame)
        }
        /// The program shows `text`, and these guesses are drawn on it from column `at`: `#` covers a cell.
        func sees(_ text: String, _ guesses: String, at: Int = 0) throws -> Bool {
            core.feed(Array(AgentScreens.codex(text).utf8))
            core.sync()
            var frame = try XCTUnwrap(EchoFrame(core))
            let row = try XCTUnwrap(frame.programCursor).row
            frame.overlay = EchoOverlay(cells: guesses.utf8.enumerated().map { i, b in
                .init(col: 2 + at + i, row: row, scalar: b == 0x23 ? 0 : UInt32(b), mask: .default)
            }, cursor: nil, unsettled: true)
            return allowed.explains(frame)
        }
        for letter in "teh".utf8 { type(.char(letter), at: 0) }
        XCTAssertTrue(try sees("t", "eh", at: 1))
        type(.edit(backspaces: 2, text: Array("he".utf8)), at: 0)
        XCTAssertTrue(try sees("t", "he", at: 1))
        XCTAssertFalse(try sees("t", "eh", at: 1))
        // Where the old text stands it has to be covered, whatever else is drawn.
        XCTAssertTrue(try sees("teh", "he", at: 1))
        XCTAssertFalse(try sees("teh", "e", at: 2))
        // The next correction is held back, by a key that was answered long before and still isn't shown.
        allowed.see(.init(time: 0.1, event: .answered, seq: seq), before: frame)
        type(.edit(backspaces: 1, text: Array("is".utf8)), at: 0.1 + EchoPredictor.overdue)
        XCTAssertTrue(try sees("t", "his", at: 1))
        XCTAssertTrue(try sees("t", "he", at: 1))
        XCTAssertFalse(try sees("t", "eh", at: 1))
        // The program shows that key: nothing is held back any more.
        core.feed(Array(AgentScreens.codex("the").utf8))
        core.sync()
        allowed.look(try XCTUnwrap(EchoFrame(core)))
        XCTAssertFalse(try sees("t", "he", at: 1))
        // What Backspace took back stays covered while more is typed.
        type(.backspace, at: 0.5)
        type(.char(0x20), at: 0.5)
        type(.char(0x61), at: 0.5)
        XCTAssertTrue(try sees("this", "#a", at: 3))
        XCTAssertFalse(try sees("this", "a", at: 4))
    }

    /// What one recording of an agent's field showed, frame by frame.
    private struct FieldRun {
        var counters = EchoPredictor.Counters()
        /// Guessed letters that went without the program showing them there.
        var taken: [String] = []
        /// Of the keys that were typed as a character, those on screen in the frame after it.
        var atOnce = 0, typed = 0
        var allowed = 0
        /// Guesses drawn after the mark.
        var afterMark = 0
    }

    /// Plays a recording of Claude Code or Codex and checks every frame that shows a guess: it is in the
    /// field, on a cell without the program's text, the character that was typed for that cell, and with
    /// exactly one cursor on screen.
    private func playField(_ name: String, split: Bool = false, screen: Double = 0, answers: Double = 0) throws -> FieldRun {
        let fixture = try EchoFixture.load(name).late(screen: screen, answers: answers)
        let player = EchoPlayer(fixture)
        player.splitsOutput = split
        var run = FieldRun(), allowed = AllowedKeys(cols: fixture.cols)
        var last: EchoFrame?
        player.play { m in
            guard let frame = EchoFrame(player.core) else { return XCTFail("\(name): no frame") }
            defer { last = frame }
            allowed.see(m, before: last)
            allowed.look(frame)
            let at = "\(name) split=\(split) late=\(screen),\(answers) at \(m.time) \(m.event)"
            if let overlay = frame.overlay {
                XCTAssertEqual(overlay.place, player.place, at)
                XCTAssertEqual(frame.cursors, 1, "\(at): cursors on screen")
                let field = Self.field(frame)
                for cell in overlay.cells {
                    XCTAssertTrue(field.contains(cell.row) && cell.col >= 2 && cell.col < fixture.cols - 1, "\(at): \(cell.col),\(cell.row) is outside the field \(field)")
                    if cell.hasGlyph, cell.mask == nil { XCTAssertEqual(frame.rows[cell.row][cell.col].scalar, 0, "\(at): a guess over the program's text") }
                }
                // The frame that is kept while an update is open has the guesses from before it.
                if overlay != last?.overlay || player.core.echo.updates.isFinished {
                    XCTAssertTrue(allowed.explains(frame), "\(at): \(overlay.cells) make something else than what was typed")
                }
                if m.mark == "secret" { run.afterMark += overlay.cells.count }
            }
            if case .typed(let kind) = m.event, case .char(let b) = kind, b != 0x20 {
                run.typed += 1
                if let end = allowed.end, frame.overlay?.cells.contains(where: { $0.col == end && $0.scalar == UInt32(b) }) ?? false { run.atOnce += 1 }
            }
            // Every guess that went: the same character is still seen, in this row or in the one the field
            // moved to, with all that stood before it. Or a later key changed the line up to there, and what
            // is seen is what it made of it.
            guard let before = last, let old = before.overlay else { return }
            for cell in old.cells where cell.hasGlyph {
                let line = before.seen(cell.row)[...cell.col]
                let kept = frame.rows.indices.contains { frame.seen($0)[...cell.col] == line }
                    || !allowed.isTyped(line, through: cell.col) && allowed.isTyped(frame.seen(cell.row)[...cell.col], through: cell.col)
                if !kept { run.taken.append("\(String(format: "%.3f", m.time)) \(m.event) '\(Character(Unicode.Scalar(cell.scalar)!))' at \(cell.col),\(cell.row)") }
            }
        }
        run.counters = player.counters
        run.allowed = allowed.count
        if Self.traces {
            print("ECHOTRACE   allowed keys \(allowed.keys.keys.sorted())")
            print("ECHOTRACE \(name) split=\(split) late=\(screen),\(answers) at once \(run.atOnce)/\(run.typed) allowed=\(run.allowed) \(run.counters) taken=\(run.taken)")
        }
        return run
    }

    /// The rows of the field on screen, read without the app's own rules.
    private static func field(_ frame: EchoFrame) -> ClosedRange<Int> {
        let rows = frame.rows.map { $0.map(\.scalar) }
        if let bottom = rows.lastIndex(where: { $0[0] == 0x2500 && $0[1] == 0x2500 }),
           let top = rows[..<bottom].lastIndex(where: { $0[0] == 0x2500 && $0[1] == 0x2500 }) { return (top + 1)...(bottom - 1) }
        guard let first = rows.lastIndex(where: { $0[0] == 0x203A }) else { return -1...(-1) }
        return first...((rows[first...].firstIndex { $0.allSatisfy { $0 == 0 } } ?? rows.count) - 1)
    }

    private static let recordings: [String] = {
        let places = ["message-48-150", "message-48-1000", "message-100-1000", "edits-48-150", "edits-100-1000", "words-100-1000", "busy-100-1000", "question-100-1000"]
        return ["claude", "claude-full", "codex"].flatMap { agent in places.map { "\(agent)-\($0)" } } + ["codex-secret-48-150"]
    }()

    /// How many of a recording's characters show in the frame after they were typed. In a sentence without
    /// a pause that is 36% at 48 columns and 81% at 100: a line ends at its row's end.
    private static func atOnce(_ name: String) -> Int {
        let counts = ["message-48": 34, "message-100": 76, "edits-48": 15, "edits-100": 13, "words-100": 17, "busy-100": 44, "question-100": 26]
        return counts.first { name.contains($0.key) }?.value ?? 0
    }

    func testWhatIsTypedToAnAgentIsGuessedRightAndOnlyInItsField() throws {
        for name in Self.recordings {
            for split in [false, true] {
                let run = try playField(name, split: split)
                let c = run.counters
                XCTAssertEqual(c.mismatched, 0, "\(name) split=\(split)")
                XCTAssertEqual(c.vanished, 0, "\(name) split=\(split)")
                // Claude Code moves "before" to the next row when it doesn't fit: its two guessed letters go.
                let moved = name.hasPrefix("claude") && name.hasSuffix("message-100-1000")
                XCTAssertEqual(run.taken.count, moved ? 2 : 0, "\(name) split=\(split): \(run.taken)")
                XCTAssertGreaterThan(run.allowed, 0, name)
                XCTAssertGreaterThanOrEqual(Double(c.drawn), 0.9 * Double(run.allowed), "\(name) split=\(split)")
                XCTAssertGreaterThanOrEqual(run.atOnce, Self.atOnce(name), "\(name) split=\(split): shown at once of \(run.typed)")
                XCTAssertEqual(run.afterMark, 0, "\(name) split=\(split): nothing in a secret question")
            }
        }
    }

    /// Answers and screens come on two connections: either may be far behind the other.
    func testAnAnswerFarFromItsScreenCostsNoGuess() throws {
        for name in Self.recordings where name.contains("-48-") && !name.contains("secret") {
            for (screen, answers) in [(0.1, 0.0), (0.2, 0), (0.3, 0), (0, 0.1), (0, 0.2), (0, 0.3)] {
                let run = try playField(name, screen: screen, answers: answers)
                let at = "\(name) screen +\(screen) answers +\(answers)"
                XCTAssertEqual(run.counters.mismatched, 0, at)
                XCTAssertEqual(run.counters.vanished, 0, at)
                XCTAssertEqual(run.taken, [], at)
                XCTAssertGreaterThanOrEqual(Double(run.counters.drawn), 0.9 * Double(run.allowed), at)
                // The first key's proof comes later, so a few less than on time.
                XCTAssertGreaterThanOrEqual(Double(run.atOnce), 0.7 * Double(Self.atOnce(name)), at)
            }
        }
    }

    /// A field's pane without a script. Time is real here: the core's own timers run.
    private func field(_ agent: AgentKind, _ screen: (String) -> String) -> GhosttyCore {
        let core = GhosttyCore(cols: 40, rows: 6)
        core.setEchoLevel(.slow, ack: (lastSeq: 0, answeredThrough: 0, settled: true))
        core.feed(Array(screen("").utf8))
        core.echoTyped(.char(0x61), in: .field(agent), seq: 1, at: EchoClock.now)
        core.echoAnswered(through: 1, at: EchoClock.now)
        core.feed(Array(screen("a").utf8))
        core.echoTyped(.char(0x62), in: .field(agent), seq: 2, at: EchoClock.now)
        core.sync()
        XCTAssertEqual(core.publishedEcho?.cells.filter(\.hasGlyph).map(\.scalar), [0x62], "\(agent)")
        return core
    }

    /// What is above the field is not read, and nothing is where no row can be its top.
    func testTheFieldIsReadFromItsTopDown() throws {
        for (agent, screen, above) in [(.claude, AgentScreens.claude("a"), 0), (.codex, AgentScreens.codex("a", above: "x\r\ny"), 2)] as [(AgentKind, String, Int)] {
            let core = GhosttyCore(cols: 40, rows: 6)
            core.feed(Array(screen.utf8))
            core.sync()
            let mark = try XCTUnwrap(AgentPrompt.topMark(of: agent))
            let (whole, part, none) = try XCTUnwrap(core.withTerminal { (t: GhosttyTerminal) in
                (GhosttyInputRows.read(t), GhosttyInputRows.read(t, downFrom: mark), GhosttyInputRows.read(t, downFrom: 0x7A))
            })
            let all = try XCTUnwrap(whole), field = try XCTUnwrap(part)
            XCTAssertEqual(field.rows, Array(repeating: "", count: above) + all.rows[above...])
            XCTAssertNotNil(AgentPrompt.mainField(field, of: agent))
            XCTAssertEqual(AgentPrompt.mainField(field, of: agent), AgentPrompt.mainField(all, of: agent))
            XCTAssertNil(none)
        }
    }

    /// A deadline that passes while an update is open runs once: nothing can be judged before it ends.
    func testACutUpdateKeepsNoTimerRunning() {
        for (agent, screen) in [(.claude, AgentScreens.claude), (.codex, { AgentScreens.codex($0) })] as [(AgentKind, (String) -> String)] {
            let core = field(agent, screen)
            core.echoAnswered(through: 2, at: EchoClock.now)
            // Something else stands there: wrong 100 ms after the answer, but the next update comes first.
            core.feed(Array((screen("zz") + "\u{1b}[?2026h").utf8))
            core.sync()
            Thread.sleep(forTimeInterval: 0.6)
            core.sync()
            XCTAssertLessThanOrEqual(core.echo.ticks.load(ordering: .relaxed), 2, "\(agent)")
            XCTAssertNil(core.publishedEcho)
            core.feed(Array("\u{1b}[?2026l".utf8))
            core.sync()
            Thread.sleep(forTimeInterval: 0.05)
            core.sync()
            XCTAssertLessThanOrEqual(core.echo.ticks.load(ordering: .relaxed), 4, "\(agent)")
            XCTAssertEqual(core.echoCounters?.mismatchedDrawn, 1, "\(agent): judged with the first finished screen")
        }
    }

    /// An update the app ends itself, after its limit, leaves half a screen: no guess on it.
    func testAScreenTheAppShowedUnfinishedHasNoGuess() {
        let core = field(.codex) { AgentScreens.codex($0) }
        core.feed(Array("\u{1b}[?2026h\u{1b}[H\u{1b}[2J› a".utf8))
        core.sync()
        XCTAssertEqual(EchoFrame(core)?.overlay?.cells.filter(\.hasGlyph).count, 1, "the frame kept meanwhile has its own")
        XCTAssertNotNil(core.lockFrame(now: CACurrentMediaTime() + 2))
        XCTAssertNil(core.frameEcho)
        core.unlockFrame()
        core.feed(Array("\u{1b}[1;4H".utf8))
        core.sync()
        XCTAssertNil(core.publishedEcho)
    }

    // MARK: Predictions off

    /// With the pane's level off, the feed path does nothing for predicted echo: no predictor is
    /// made and nothing is ever published, whatever is typed and whatever arrives.
    func testWithPredictionsOffTheFeedPathDoesNothing() throws {
        for level in [EchoLevel?.none, .off] {
            let fixture = try EchoFixture.load("zsh-typing")
            let core = GhosttyCore(cols: fixture.cols, rows: fixture.rows)
            if let level { core.setEchoLevel(level, ack: (lastSeq: 0, answeredThrough: 0, settled: true)) }
            for step in fixture.steps {
                if let hex = step.out { core.feed(EchoFixture.bytes(hex: hex)) }
                // What a host would not send at all while the level is off; sent here, it still
                // does nothing.
                if let key = step.key, let seq = step.seq { core.echoTyped(.char(key), seq: seq, at: step.t) }
                if let seq = step.answered { core.echoAnswered(through: seq, at: step.t) }
            }
            core.resize(cols: 70, rows: 20, cellWidthPx: 8, cellHeightPx: 16)
            core.sync()
            XCTAssertEqual(core.echo.created.load(ordering: .relaxed), 0, "no predictor")
            XCTAssertEqual(core.echo.publishes.load(ordering: .relaxed), 0, "nothing published")
            XCTAssertNil(core.publishedEcho)
            XCTAssertNil(core.echoCounters)
            XCTAssertFalse(core.echoUnsettled)
        }
    }

    /// The level going back to off retires the predictor once nothing is pending.
    func testTheLevelGoingOffRetiresThePredictor() throws {
        let fixture = try EchoFixture.load("zsh-typing")
        let player = EchoPlayer(fixture)
        player.play { _ in }
        XCTAssertNotNil(player.core.echoCounters)
        player.core.setEchoLevel(.off, ack: (lastSeq: 0, answeredThrough: 0, settled: true))
        player.core.sync()
        XCTAssertNil(player.core.echoCounters, "the predictor is gone")
        XCTAssertNil(player.core.publishedEcho)
        XCTAssertEqual(player.core.echo.created.load(ordering: .relaxed), 1)
    }
}
