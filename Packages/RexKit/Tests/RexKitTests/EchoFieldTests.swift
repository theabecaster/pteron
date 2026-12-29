import XCTest
@testable import RexKit

/// The prediction engine in an agent's message field, against invented screens. What the real
/// programs draw is in the app's `EchoScriptTests`.
final class EchoFieldTests: XCTestCase {
    /// An agent's pane: the field's mark `>` at the row's start, the text from column 2, the cursor behind
    /// it. Codex shows the terminal's cursor; Claude Code hides it and paints its cell.
    private final class Pane {
        let s: EchoScript
        let agent: AgentKind
        var row: Int
        var text: String

        init(_ agent: AgentKind = .codex, text: String = "", row: Int = 10, cols: Int = 40, level: EchoLevel = .slow, listened: Bool = true, typedInto: Bool = true) {
            s = EchoScript(level: level, cols: cols, listened: listened, typedInto: typedInto)
            s.place = .field(agent)
            self.agent = agent
            self.row = row
            self.text = text
            show(text)
        }

        /// The program's next finished screen, with the field on `row`.
        func show(_ text: String, row: Int? = nil, updates: Bool = true, change: (inout FakeEchoGrid) -> Void = { _ in }) {
            let old = self.row
            self.text = text
            self.row = row ?? old
            s.output { g in
                if updates { g.updates.begin() }
                g.cells[old] = Array(repeating: .blank, count: g.cols)
                draw(&g)
                change(&g)
                if updates { g.updates.end() }
            }
        }

        private func draw(_ g: inout FakeEchoGrid) {
            var cells = Array(repeating: EchoCell.blank, count: g.cols)
            cells[0].scalar = 0x3e
            for (i, u) in text.unicodeScalars.enumerated() { cells[2 + i].scalar = u.value }
            g.cursorX = 2 + text.unicodeScalars.count
            g.cursorY = row
            g.cursorVisible = agent == .codex
            cells[g.cursorX].inverse = agent == .claude
            g.cells[row] = cells
            g.fieldFound = EchoField(markRow: row, first: text.unicodeScalars.first?.value)
        }

        /// Types and answers the line's first key, which the program shows.
        func proven(_ first: String) {
            s.type(first)
            show(text + first)
            s.answerAll()
        }

        /// Types `keys` where no line can start, each answered at once while the screen stands still, and
        /// lets `late` seconds pass (0.2 or more: then only these keys are in the way of a line).
        func unguessed(_ keys: String, late: Double = 0.2) {
            _ = s.boundary()
            s.answerAll()
            s.advance(EchoPredictor.memory - 0.2)
            let placed = c.placed
            for seq in s.type(keys) { s.answer(seq) }
            s.settle()
            s.advance(late)
            XCTAssertEqual(c.placed, placed)
        }

        func edit(_ text: String) { s.key(EchoInputClassifier.classify(edit: Array(text.utf8))) }
        var c: EchoPredictor.Counters { s.p.counters }
        var line: String { s.visible(row) }
    }

    func testTheFirstKeyProvesTheFieldAndTheRestShowsAtOnce() {
        for agent in [AgentKind.codex, .claude] {
            let p = Pane(agent)
            p.s.type("r")
            XCTAssertNil(p.s.overlay, "\(agent): the first key is never drawn")
            p.s.type("e")
            XCTAssertNil(p.s.overlay)
            p.show("r")
            p.s.answer(1)
            XCTAssertEqual(p.line, "> re", "\(agent)")
            p.s.type("ad")
            XCTAssertEqual(p.line, "> read")
            p.show("read")
            p.s.answerAll()
            XCTAssertNil(p.s.overlay)
            XCTAssertEqual(p.c.confirmed, 4)
            XCTAssertNil(p.s.p.takeInputModeRequest(), "the tty is never read")
        }
    }

    func testCodexKeepsTheTerminalsCursorAndClaudeCodeItsPaintedOne() {
        let codex = Pane()
        codex.proven("a")
        codex.s.type("b")
        XCTAssertEqual(codex.s.overlay?.cursor, .init(col: 4, row: 10))
        XCTAssertNil(codex.s.overlay?.painted)

        let claude = Pane(.claude)
        claude.proven("a")
        claude.s.type("b")
        XCTAssertNil(claude.s.overlay?.cursor)
        XCTAssertEqual(claude.s.overlay?.painted, .init(at: .init(col: 4, row: 10), color: .default))
        XCTAssertEqual(claude.s.overlay?.cells, [.init(col: 3, row: 10, scalar: 0x62, mask: .default, underlined: true)], "the painted cell is covered")
        // Back at the program's cell: neither.
        claude.s.type("\u{7f}")
        XCTAssertNil(claude.s.overlay)
        // One further back: the stale letter and the painted cell are both covered.
        claude.show("ab")
        claude.s.type("c")
        claude.s.type("\u{7f}")
        XCTAssertEqual(claude.s.overlay?.painted?.at, .init(col: 3, row: 10))
        XCTAssertEqual(Set(claude.s.overlay?.cells.filter { $0.mask != nil }.map(\.col) ?? []), [3, 4])
        XCTAssertEqual(claude.line, "> a")
    }

    func testUnpaintedCellDrawsNothing() {
        let p = Pane(.claude)
        p.proven("a")
        p.s.type("b")
        XCTAssertNotNil(p.s.overlay)
        p.show("a") { $0.cells[10][3].inverse = false }
        XCTAssertNil(p.s.overlay)
        let placed = p.c.placed
        p.s.answerAll()
        p.s.type("c")
        XCTAssertEqual(p.c.placed, placed, "and nothing starts")
        XCTAssertEqual(p.c.mismatched, 0)
    }

    func testWithoutUpdatesNothing() {
        let s = EchoScript()
        s.place = .field(.codex)
        s.output { g in
            g.write("> ")
            g.fieldFound = EchoField(markRow: 0)
        }
        s.type("ab")
        s.echo("ab")
        s.answerAll()
        s.type("cd")
        XCTAssertEqual(s.p.counters.placed, 0)
        XCTAssertTrue(s.history.allSatisfy { $0 == nil })
    }

    func testAnythingButThePlainMainFieldStartsNothing() {
        let changes: [(String, (inout FakeEchoGrid) -> Void)] = [
            ("another field", { $0.fieldFound = nil }), ("insert mode or all keys reported", { $0.fieldAllows = false }),
            ("text behind the cursor", { $0.cells[10][20].scalar = 0x78 }), ("a command", { $0.fieldFound?.first = 0x2f }),
            ("the cursor hidden", { $0.cursorVisible = false }), ("a wrap waiting", { $0.pendingWrap = true }),
        ]
        for (what, change) in changes {
            let p = Pane(text: "x")
            p.show("x", change: change)
            p.s.type("a")
            XCTAssertEqual(p.c.placed, 0, what)
        }
        for first in "/!#?" {
            let p = Pane()
            p.s.type(String(first))
            XCTAssertEqual(p.c.placed, 0, "\(first) in an empty field")
            let q = Pane(text: "x ")
            q.s.type(String(first))
            XCTAssertEqual(q.c.placed, 1, "\(first) behind text")
        }
    }

    /// The hint of an empty field stands in the way of no key, and nothing is drawn over it.
    func testTypingOnOverTheHint() {
        let p = Pane()
        p.show("") { g in
            for (i, u) in "Ask Codex".unicodeScalars.enumerated() { g.cells[10][2 + i].scalar = u.value }
            g.fieldFound = EchoField(markRow: 10, hinted: true)
        }
        p.s.type("read")
        XCTAssertEqual(p.c.placed, 4)
        XCTAssertNil(p.s.overlay)
        p.show("r")
        p.s.answer(1)
        XCTAssertEqual(p.line, "> read")
    }

    func testEmptiedLineStartsAnew() {
        let p = Pane()
        p.proven("a")
        p.s.type("b\u{7f}\u{7f}")
        XCTAssertEqual(p.line, ">")
        let placed = p.c.placed
        p.s.type("!")
        XCTAssertEqual(p.c.placed, placed, "nothing is added to an emptied line")
        // The program took the `!` as a mode.
        p.show("") { $0.cells[10][0].scalar = 0x21; $0.fieldFound = nil }
        p.s.answerAll()
        p.s.type("ls")
        XCTAssertEqual(p.c.placed, placed)
        XCTAssertNil(p.s.overlay)
    }

    /// An empty field shows its hint again: that says nothing against the guesses.
    func testTheHintComesBackOverAnEmptiedLine() {
        let p = Pane()
        p.proven("a")
        p.s.type("b\u{7f}\u{7f}")
        p.s.answerAll()
        p.show("") { g in
            for (i, u) in "Ask Codex".unicodeScalars.enumerated() { g.cells[10][2 + i].scalar = u.value }
            g.fieldFound = EchoField(markRow: 10, hinted: true)
        }
        XCTAssertNil(p.s.overlay)
        XCTAssertEqual(p.c.mismatched, 0)
        XCTAssertEqual(p.c.confirmed, 4)
        p.s.advance(EchoPredictor.overdue)
        p.s.type("c")
        XCTAssertEqual(p.c.placed, 5, "the next line starts")
    }

    func testTypedAheadAfterReturn() {
        let p = Pane()
        p.proven("a")
        p.s.type("b\r")
        let placed = p.c.placed
        p.s.type("xy")
        XCTAssertEqual(p.c.placed, placed, "nothing starts until everything is answered")
        p.show("xy")
        p.s.answerAll()
        XCTAssertNil(p.s.overlay)
        p.s.advance(EchoPredictor.memory)
        p.s.tick()
        p.s.type("z")
        XCTAssertEqual(p.c.placed, placed + 1)
        XCTAssertNil(p.s.overlay, "and its first key stays undrawn")
        XCTAssertEqual(p.c.mismatched, 0)
    }

    func testTheRowsEndStaysFree() {
        let p = Pane(cols: 12)
        p.proven("a")
        p.s.type("bcdefghij")
        XCTAssertEqual(p.line, "> abcdefgh", "two cells stay free")
        // The program wraps the word: the letters go with that screen, and nothing is locked.
        p.show("", row: 9) { $0.cells[10] = $0.cells[9]; $0.cells[10][0].scalar = 0; $0.cursorY = 10; $0.cursorX = 5 }
        XCTAssertNil(p.s.overlay)
        XCTAssertEqual(p.c.mismatched, 0)
    }

    func testTheWordThatMovesTakesItsGuessesAlong() {
        let p = Pane(cols: 12)
        p.proven("a")
        p.s.type(" bcdefghi")
        XCTAssertEqual(p.line, "> a bcdefg")
        p.show("a") { g in
            for (i, u) in "bcdefghi".unicodeScalars.enumerated() { g.cells[11][2 + i].scalar = u.value }
            g.cursorX = 10
            g.cursorY = 11
        }
        XCTAssertNil(p.s.overlay)
        XCTAssertEqual(p.c.resets, 1)
        XCTAssertEqual(p.c.mismatched, 0)
        p.s.answerAll()
        p.show("i", row: 12)
        p.s.advance(EchoPredictor.overdue)
        p.s.type("y")
        XCTAssertGreaterThan(p.c.placed, 8, "the next line starts")
    }

    func testTheLineIsFoundWhereTheFieldMoved() {
        for closed in [false, true] {
            let p = Pane()
            p.proven("a")
            p.s.type("bc")
            if closed { _ = p.s.boundary() }
            p.show("a", row: closed ? 8 : 15) { if closed { $0.cursorY = 10 } }
            if closed {
                XCTAssertNil(p.s.overlay, "the program wrote on below it")
            } else {
                XCTAssertEqual(p.line, "> abc")
                XCTAssertEqual(p.s.overlay?.cells.map(\.row), [15, 15])
            }
            XCTAssertEqual(p.c.mismatched, 0)
        }
    }

    func testTwinRowsDropTheLine() {
        let p = Pane()
        p.proven("a")
        p.s.type("bc")
        _ = p.s.boundary()
        XCTAssertEqual(p.line, "> abc")
        p.show("a") { $0.cells[8] = $0.cells[10] }
        XCTAssertNil(p.s.overlay)
        XCTAssertEqual(p.c.resets, 1)
        XCTAssertEqual(p.c.mismatched, 0)
    }

    func testCutUpdateIsNotFinished() {
        let p = Pane()
        p.proven("a")
        p.s.type("b")
        p.s.output { $0.updates.begin() }
        XCTAssertNil(p.s.overlay, "rows of an open update get no guess: the frame kept meanwhile has its own")
        p.s.type("c")
        XCTAssertEqual(p.c.placed, 3, "a key typed meanwhile is added unseen")
        p.s.output { $0.updates.lose() }
        XCTAssertNil(p.s.overlay)
        // Half a screen is no evidence, whatever is on it.
        p.s.output { $0.cells[10][2].scalar = 0x7a }
        p.s.answerAll()
        p.s.advance(0.2)
        p.s.tick()
        XCTAssertEqual(p.c.mismatched, 0)
        p.show("a")
        XCTAssertEqual(p.line, "> abc")
        let q = Pane()
        q.s.output { $0.updates.begin() }
        q.s.type("a")
        XCTAssertEqual(q.c.placed, 0, "no line starts in an open update")
    }

    /// The deadlines of a line whose update never ends: each is met once.
    func testADeadlineInACutUpdateIsMetOnce() {
        let p = Pane()
        p.proven("a")
        p.s.type("b")
        p.s.answerAll()
        p.show("z")
        XCTAssertNotNil(p.s.p.nextDeadline())
        p.s.output { $0.updates.begin() }
        var ticks = 0
        while let due = p.s.p.nextDeadline(), ticks < 100 {
            p.s.now = max(p.s.now, due) + 0.001
            p.s.tick()
            ticks += 1
        }
        XCTAssertEqual(ticks, 1, "only the cap")
        XCTAssertEqual(p.c.capped, 1)
    }

    func testWordTakenBackBriefly() {
        let p = Pane()
        p.proven("r")
        p.s.type("ead")
        p.show("read")
        p.s.answerAll()
        p.s.type(" t")
        p.show("r")
        XCTAssertNil(p.s.overlay, "nothing is drawn over a screen that lacks the line")
        p.s.answer(p.s.seq)
        p.s.advance(0.06)
        p.show("read")
        XCTAssertEqual(p.line, "> read t")
        p.show("read t")
        XCTAssertEqual(p.c.mismatched, 0)
        XCTAssertEqual(p.c.resets, 0)
    }

    func testContraryCellsHideAtOnceAndAreWrongLater() {
        let p = Pane()
        p.proven("a")
        p.s.type("b")
        p.s.answer(2)
        p.show("ax")
        XCTAssertNil(p.s.overlay)
        XCTAssertEqual(p.c.mismatched, 0)
        XCTAssertEqual(p.s.p.nextDeadline() ?? 0, p.s.now + EchoPredictor.patience, accuracy: 0.001)
        p.s.advance(EchoPredictor.patience + 0.001)
        p.s.tick()
        XCTAssertEqual(p.c.mismatchedDrawn, 1)
        XCTAssertNil(p.s.p.nextDeadline())
    }

    func testASwallowedKeyGoesWithTheCap() {
        let p = Pane()
        p.proven("a")
        p.s.type("b")
        p.s.answerAll()
        p.show("a")
        XCTAssertEqual(p.line, "> ab", "not there yet is no proof")
        p.s.advance(EchoPredictor.cap)
        p.s.tick()
        XCTAssertNil(p.s.overlay)
        XCTAssertEqual(p.c.vanished, 1)
    }

    /// A letter typed and taken back shows nothing: at the cap nothing goes from the screen. One that
    /// is on the frame kept during an update does.
    func testACapCountsOnlyWhatWasOnScreen() {
        for update in [false, true] {
            for (keys, vanished) in [("bc\u{7f}", 0), ("bc", 1)] {
                let p = Pane()
                p.proven("a")
                p.s.type(keys)
                p.show("ab")
                p.s.answerAll()
                if update { p.s.output { $0.updates.begin() } }
                p.s.advance(EchoPredictor.cap)
                p.s.tick()
                XCTAssertEqual(p.c.capped, 1, "\(keys.count) update=\(update)")
                XCTAssertEqual(p.c.vanished, vanished, "\(keys.count) update=\(update)")
            }
        }
    }

    /// Return ends a line before its first key showed: a blank row is no proof of a typed space.
    func testALineThatEndedNeedsItsProofToo() {
        let p = Pane()
        p.s.type(" x\r")
        p.show("")
        p.s.answer(1)
        XCTAssertNil(p.s.overlay)
        XCTAssertEqual(p.c.confirmed, 0)
    }

    /// The program's cursor is painted elsewhere only from a blank cell to a blank cell.
    func testTheCursorIsNeverPaintedOverText() {
        for agent in [AgentKind.claude, .codex] {
            let p = Pane(agent)
            p.proven("a")
            p.s.type("b")
            _ = p.s.boundary()
            // The arrow is done already: the cursor stands on the letter, which no answer confirmed yet.
            p.show("ab") { g in
                g.cells[10][4].inverse = false
                g.cells[10][3].inverse = agent == .claude
                g.cursorX = 3
            }
            XCTAssertNil(p.s.overlay, "\(agent)")
            p.s.answerAll()
            XCTAssertEqual(p.c.confirmed, 2, "\(agent)")

            let q = Pane(agent)
            q.proven("a")
            q.s.type("b")
            XCTAssertNotNil(q.s.overlay)
            q.show("a") { $0.cells[10][4].scalar = 0x7a }
            XCTAssertNil(q.s.overlay, "\(agent): text where the cursor would go")
        }
    }

    /// Text the program shows is not covered when its cursor already stands on it: a paste put back the
    /// letter that a Backspace took, and an arrow went to it.
    func testNothingIsTakenFromUnderTheCursor() {
        for agent in [AgentKind.claude, .codex] {
            let p = Pane(agent)
            p.proven("a")
            p.s.type("b\u{7f}")
            _ = p.s.boundary()
            _ = p.s.boundary()
            p.show("ab") { g in
                g.cells[10][4].inverse = false
                g.cells[10][3].inverse = agent == .claude
                g.cursorX = 3
            }
            XCTAssertNil(p.s.overlay, "\(agent)")
            XCTAssertEqual(p.line, "> ab", "\(agent)")
        }
    }

    /// The answer may be here long before the screen: until then the hint says nothing about the key.
    func testTheHintStandsUntilTheFirstKeyShows() {
        func hint(_ g: inout FakeEchoGrid) {
            for (i, u) in "Ask Codex".unicodeScalars.enumerated() { g.cells[10][2 + i].scalar = u.value }
            g.fieldFound = EchoField(markRow: 10, hinted: true)
        }
        let p = Pane()
        p.show("", change: hint)
        p.s.type("r")
        p.s.answerAll()
        p.s.advance(0.3)
        p.s.tick()
        p.s.type("e")
        XCTAssertEqual(p.c.placed, 2)
        p.show("r")
        XCTAssertEqual(p.line, "> re")

        // A key the program never shows goes with the cap, and one before a Return sooner. Neither locks.
        for end in ["", "\r"] {
            let q = Pane()
            q.show("", change: hint)
            q.s.type("r" + end)
            q.s.answerAll()
            q.s.advance(end.isEmpty ? EchoPredictor.cap : EchoPredictor.patience)
            q.s.tick()
            q.s.type("s")
            q.show("s")
            q.s.answerAll()
            q.s.advance(EchoPredictor.memory)
            q.s.type("t")
            XCTAssertEqual(q.c.placed, 2, end)
            XCTAssertEqual(q.c.mismatched, 0)
        }
    }

    /// A hint that comes or changes before the echo is no wrong guess: the next key may start a line.
    func testAnotherHintBeforeTheFirstKeyShows() {
        let p = Pane()
        p.s.type("r")
        p.show("") { g in for (i, u) in "Try this".unicodeScalars.enumerated() { g.cells[10][2 + i].scalar = u.value } }
        p.s.answerAll()
        p.s.advance(EchoPredictor.patience)
        p.s.tick()
        XCTAssertEqual(p.c.mismatched, 0)
        p.show("r")
        p.s.advance(EchoPredictor.overdue)
        p.s.type("e")
        XCTAssertEqual(p.c.placed, 2)
    }

    /// Text that contradicts a key whose answer is still to come is hidden, and judged after it.
    func testContraryCellsWaitForTheLastAnswer() {
        let p = Pane()
        p.proven("a")
        p.s.type("bc")
        p.s.answer(2)
        p.s.advance(0.2)
        p.show("abx")
        XCTAssertNil(p.s.overlay)
        XCTAssertNotEqual(p.s.p.nextDeadline() ?? 0, p.s.now + EchoPredictor.patience, accuracy: 0.001)
        p.s.advance(0.2)
        p.s.tick()
        XCTAssertEqual(p.c.mismatched, 0)
        p.s.answer(3)
        XCTAssertEqual(p.c.mismatched, 0)
        p.s.advance(EchoPredictor.patience + 0.001)
        p.s.tick()
        XCTAssertEqual(p.c.mismatchedDrawn, 1)
    }

    /// The word a program takes back for a moment, on a link whose screens come long after the answers.
    func testAWordTakenBackLongAfterItsAnswer() {
        let p = Pane()
        p.proven("r")
        p.s.type("ead")
        p.s.answerAll()
        p.s.advance(0.3)
        p.show("r e")
        XCTAssertNil(p.s.overlay)
        p.s.advance(0.06)
        p.s.tick()
        p.show("rea")
        XCTAssertEqual(p.line, "> read")
        XCTAssertEqual(p.c.resets + p.c.mismatched, 0)
    }

    /// The screen is always a key ahead of the answers: what it shows confirms the keys answered so far.
    func testScreensAheadOfTheirAnswersConfirm() {
        let p = Pane()
        p.proven("a")
        for (n, key) in "bcdefghijklmno".enumerated() {
            p.s.type(String(key))
            p.show(p.text + String(key))
            p.s.answer(n + 1)
            XCTAssertEqual(p.c.confirmed, n + 1)
            p.s.advance(0.14)
            p.s.tick()
        }
        p.s.type("p")
        XCTAssertEqual(p.line, "> abcdefghijklmnop")
        XCTAssertEqual(p.c.capped, 0)
    }

    /// A key that is no guess shows long after its answer. A line that starts before would take its letter
    /// for its own first key, and stand one column off.
    func testALetterThatIsStillOwedOpensNoLine() {
        // What was typed before with an answer for each, the next keys, and the screens that come then.
        for (text, before, keys, screens) in [
            ("w", "e", "ek", ["we", "wee", "week"]),
            // Two writes answered while the screen stands still.
            ("s", "ne", "ne", ["sn", "sne", "snen"]), ("s", "ee", "e", ["se", "see", "seee"]),
        ] {
            for late in [0.2, 2, 9] {
                for answerFirst in [true, false] {
                    let p = Pane(text: text)
                    p.unguessed(before, late: late)
                    p.s.type(keys)
                    for screen in screens {
                        if answerFirst { p.s.answerAll() }
                        p.show(screen)
                        XCTAssertNil(p.s.overlay, "\(before) then \(keys), \(late) s late: \(p.line)")
                        p.s.answerAll()
                        XCTAssertNil(p.s.overlay, "\(before) then \(keys), \(late) s late: \(p.line)")
                    }
                    XCTAssertEqual(p.c.mismatched, 0)
                }
            }
        }
    }

    /// Any other letter opens one, as soon as the letter typed last is on the screen.
    func testAnotherLetterOpensALineBehindTheLetterTypedLast() {
        let p = Pane(text: "s")
        p.unguessed("ee")
        p.s.type("n")
        XCTAssertEqual(p.c.placed, 0)
        p.show("seen")
        p.s.answerAll()
        p.s.type("!")
        XCTAssertEqual(p.c.placed, 1)
        p.show("seen!")
        p.s.answerAll()
        p.s.type("e")
        XCTAssertEqual(p.line, "> seen!e")
    }

    /// Whatever was answered or shown since: the old letter may still be on its way.
    func testNothingButTimeForgetsALetter() {
        // An unchanged screen, a line that was cancelled on it, a line that was proven and went.
        for between in ["", "x\u{7f}", "x"] {
            // "ban" ends as "an" does, so the letter typed last seems to be there.
            let p = Pane(text: "ban")
            p.unguessed("an")
            p.s.type(between)
            p.show(between == "x" ? "banx" : "ban")
            p.s.answerAll()
            p.s.p.reset()
            let base = p.text
            p.s.type("as")
            p.show(base + "a")
            p.s.answerAll()
            XCTAssertNil(p.s.overlay, "after '\(between)': \(p.line)")
            XCTAssertEqual(p.c.mismatched, 0)
        }
        let p = Pane(text: "ban")
        p.unguessed("an")
        p.s.advance(EchoPredictor.memory)
        p.s.type("as")
        p.show("bana")
        p.s.answerAll()
        XCTAssertEqual(p.line, "> banas")
    }

    /// The 10 s of a letter begin with its answer, or when it is dropped.
    func testALetterThatWaitsForItsAnswerIsNotForgotten() {
        for dropped in [false, true] {
            let p = Pane(text: "ban")
            _ = p.s.boundary()
            p.s.answerAll()
            p.s.advance(EchoPredictor.memory - 0.2)
            p.s.type("a")
            p.s.advance(EchoPredictor.memory + 2)
            p.s.type("n")
            XCTAssertEqual(p.c.placed, 0)
            if dropped { p.s.p.cleared(.unknown, through: p.s.seq, at: p.s.now) }
            p.s.answerAll()
            p.s.type("as")
            p.show("bana")
            p.s.answerAll()
            XCTAssertNil(p.s.overlay, "dropped \(dropped): \(p.line)")
            XCTAssertEqual(p.c.placed, 0)
            p.s.advance(EchoPredictor.memory)
            p.show("banas")
            p.s.type("a")
            XCTAssertEqual(p.c.placed, 1)
        }
        // The letters of a line that went.
        let p = Pane()
        p.proven("a")
        p.s.type("b")
        p.s.p.reset()
        p.s.advance(EchoPredictor.memory + 2)
        p.show("ab")
        p.s.answerAll()
        let placed = p.c.placed
        p.s.type("b")
        XCTAssertEqual(p.c.placed, placed)
    }

    /// A pane that comes to the front types nothing: it stands in no line's way, but ends the one there is.
    func testAFocusReportIsNoKey() {
        // The predictor came after a report and nothing else.
        let p = Pane(text: "ban", listened: false, typedInto: false)
        p.s.p.settled(after: 0)
        p.s.focus()
        p.s.type("as")
        p.show("bana")
        p.s.answerAll()
        XCTAssertEqual(p.line, "> banas")
        p.show("banas")
        p.s.focus()
        p.s.type("ed")
        XCTAssertNil(p.s.overlay, "the next letter needs a proof")
        p.show("banase")
        p.s.answerAll()
        XCTAssertEqual(p.line, "> banased")
        XCTAssertEqual(p.c.placed, 4)
    }

    /// The screen a cancelled line leaves is the one from before it.
    func testACancelledLineIsNotShownByAnUnchangedScreen() {
        for hinted in [false, true] {
            let p = Pane(text: hinted ? "" : "ban")
            func still(_ g: inout FakeEchoGrid) {
                guard hinted else { return }
                for (i, u) in "Ask Codex".unicodeScalars.enumerated() { g.cells[10][2 + i].scalar = u.value }
                g.fieldFound = EchoField(markRow: 10, hinted: true)
            }
            p.show(p.text, change: still)
            p.s.type("x\u{7f}")
            p.s.answerAll()
            p.show(p.text, change: still)
            XCTAssertEqual(p.c.confirmed, 0)
            p.s.advance(EchoPredictor.cap)
            p.s.tick()
            p.s.type("xy")
            p.show(p.text + "x")
            p.s.answerAll()
            XCTAssertNil(p.s.overlay, p.line)
        }
        // Nor what a proven line took back before it ended.
        let p = Pane()
        p.proven("a")
        p.s.type("x\u{7f}")
        _ = p.s.boundary()
        p.show("a")
        p.s.answerAll()
        XCTAssertEqual(p.c.confirmed, 1)
    }

    /// What was typed before the predictor was there is not known. The write that turned it on is answered
    /// before it can hear of it.
    func testWhatWasTypedBeforeOpensNoLine() {
        let p = Pane(text: "w", listened: false)
        p.s.answer(0)
        p.s.settle()
        p.show("w")
        p.s.type("ek")
        p.show("we")
        p.s.answerAll()
        XCTAssertNil(p.s.overlay, p.line)
        XCTAssertEqual(p.c.placed, 0)
        p.show("week")
        p.s.advance(EchoPredictor.memory)
        p.s.type("e")
        XCTAssertEqual(p.c.placed, 1)
    }

    /// A Return that empties the field takes all with it that was typed before.
    func testAnEmptyFieldAfterItsReturnForgetsWhatWasTyped() {
        let enter = EchoInputClassifier.classify([0x0d])
        func opens(_ text: String, _ typed: String, _ end: EchoInputKind, after: String = "") -> Bool {
            let p = Pane(text: text)
            p.unguessed("h", late: 0.3)
            p.s.type(typed)
            p.s.key(end)
            p.s.answerAll()
            p.show(after)
            p.s.advance(EchoPredictor.patience)
            p.s.tick()
            let placed = p.c.placed
            p.s.type("h")
            return p.c.placed > placed
        }
        XCTAssertTrue(opens("oh", "", enter))
        XCTAssertFalse(opens("oh", "", enter, after: "oh"), "it is not empty yet")
        XCTAssertFalse(opens("", "", enter), "it was empty before, so this may be the screen from then")
        XCTAssertFalse(opens("h", "\u{7f}", enter), "the Backspace may have emptied it")
        XCTAssertFalse(opens("oh", "", EchoInputClassifier.action), "it may have emptied the field and typed on")
        for bytes in [[0x03], [0x15, 0x0d], [0x0d, 0x61], [0x0a]] as [[UInt8]] { XCTAssertFalse(opens("oh", "", EchoInputClassifier.classify(bytes)), "\(bytes)") }
        XCTAssertFalse(opens("oh", "", .boundary(newLine: false)))
    }

    /// The keys of a line that went are owed too, and dropped input stands in no way for long.
    func testWhatALineLeavesBehindIsOwed() {
        let p = Pane()
        p.proven("a")
        p.s.type("bc")
        p.s.output { _ in }
        p.s.p.reset()
        p.s.answerAll()
        p.s.type("b")
        XCTAssertEqual(p.c.placed, 3)
        p.show("abcb")
        p.s.p.cleared(.fence, through: p.s.seq, at: p.s.now)
        p.s.answerAll()
        p.s.type("d")
        XCTAssertEqual(p.c.placed, 4)
    }

    /// What is no letter may show any.
    func testWhatIsNoLetterOpensNoLineEither() {
        for (text, before, key, screens) in [("ss", "\u{7f}", "s", ["s", "ss", "sss"]), ("@fil", "\t", "e", ["@file", "@filee"])] {
            let p = Pane(text: text)
            p.s.type(before)
            p.s.answerAll()
            p.s.advance(1)
            p.s.type(key)
            for screen in screens {
                p.show(screen)
                p.s.answerAll()
                p.s.type(key)
                XCTAssertNil(p.s.overlay, "\(before.debugDescription) then \(key): \(p.line)")
            }
        }
    }

    /// In vim's NORMAL mode a key is a command. Claude Code's screen says only once it changed that `i`
    /// began INSERT, and the `i` typed next must not prove the first.
    func testAKeyThatChangesTheModeProvesNothing() {
        let p = Pane(.claude)
        p.s.type("iin")
        XCTAssertEqual(p.c.placed, 3)
        p.show("") { $0.fieldFound?.inserts = true }
        p.show("i") { $0.fieldFound?.inserts = true }
        p.s.answer(1)
        XCTAssertNil(p.s.overlay, p.line)
        XCTAssertEqual(p.c.mismatched, 0)
        // In INSERT all along.
        let q = Pane(.claude)
        q.show("") { $0.fieldFound?.inserts = true }
        q.s.type("in")
        q.show("i") { $0.fieldFound?.inserts = true }
        q.s.answer(1)
        XCTAssertEqual(q.line, "> in")
    }

    // MARK: Several characters in one write

    func testACorrectedWordShowsAtOnce() {
        let p = Pane()
        p.proven("a")
        p.s.type(" teh")
        p.edit("\u{7f}\u{7f}he ")
        XCTAssertEqual(p.line, "> a the")
        XCTAssertEqual(p.s.overlay?.cursor?.col, 8)
        p.show("a teh")
        XCTAssertEqual(p.line, "> a the")
        p.show("a the ")
        p.s.answerAll()
        XCTAssertNil(p.s.overlay)
        XCTAssertEqual(p.c.confirmed, p.c.placed)
    }

    func testASwipedWordIsItsOwnProofAsAWhole() {
        let p = Pane()
        p.edit("read")
        p.edit(" the")
        XCTAssertNil(p.s.overlay)
        p.s.answerAll()
        p.show("r")
        XCTAssertNil(p.s.overlay, "a part of the word proves nothing")
        p.show("read")
        XCTAssertEqual(p.line, "> read the")
        XCTAssertEqual(p.c.confirmed, 4)
    }

    /// A part of the word can look like what a later Backspace makes of it.
    func testAPartOfASwipedWordIsNoProofForALaterKey() {
        let p = Pane()
        p.edit("read")
        p.s.type("\u{7f}x")
        p.s.answer(1)
        p.show("rea")
        XCTAssertNil(p.s.overlay)
        XCTAssertEqual(p.c.confirmed, 0)
        p.show("read")
        XCTAssertEqual(p.line, "> reax")
        XCTAssertEqual(p.c.confirmed, 4)
    }

    /// Nor is what later keys made of it: the word never stood there as it was typed.
    func testASwipedWordThatWasChangedIsNoProof() {
        for ended in [false, true] {
            let p = Pane()
            p.edit("read")
            p.s.type("\u{7f}\u{7f}xy")
            if ended { _ = p.s.boundary() }
            p.s.answer(1)
            p.show("rex")
            XCTAssertNil(p.s.overlay, p.line)
            p.s.answerAll()
            p.show("rexy")
            XCTAssertEqual(p.c.confirmed, 0)
        }
    }

    func testEditBeforeTheLine() {
        // Into the text from before the line, or on past its start: all of it or nothing.
        for edit in ["\u{7f}\u{7f}\u{7f}he", "\u{7f}\u{7f}he"] {
            let p = Pane(text: "x")
            p.proven("a")
            p.s.type("b")
            let placed = p.c.placed
            p.edit(edit)
            XCTAssertEqual(p.c.placed, placed)
            XCTAssertEqual(p.line, "> xab", "and the line has ended")
            p.s.type("c")
            XCTAssertEqual(p.c.placed, placed)
        }
        let p = Pane(text: "teh")
        p.edit("\u{7f}\u{7f}he")
        XCTAssertEqual(p.c.placed, 0, "a correction starts no line")
        // The program shows something else for a long text.
        let q = Pane()
        q.proven("a")
        q.edit("bcd")
        XCTAssertEqual(q.line, "> abcd")
        q.show("a[1]")
        XCTAssertNil(q.s.overlay)
    }

    func testTheShellTakesAnEditAsTheEndOfItsLine() {
        let s = EchoScript()
        s.prompt()
        s.typeEchoed("a")
        s.key(EchoInputClassifier.classify(edit: Array("bc".utf8)))
        XCTAssertNil(s.overlay)
        XCTAssertEqual(s.p.counters.placed, 1)
    }

    func testAChangeOfPlaceEndsTheLine() {
        let p = Pane()
        p.proven("a")
        p.s.type("b")
        p.s.place = .prompt
        p.s.type("c")
        XCTAssertEqual(p.c.placed, 2)
        p.s.place = .field(.claude)
        p.s.type("d")
        XCTAssertEqual(p.c.placed, 2)
    }
}
