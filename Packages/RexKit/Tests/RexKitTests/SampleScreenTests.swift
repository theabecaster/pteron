import XCTest
@testable import RexKit

/// The sample's screen against a small terminal that reads its output: what the terminal ends
/// up showing must be what the screen says it shows, at any size and with any characters.
@MainActor
final class SampleScreenTests: XCTestCase {
    func testWidths() {
        XCTAssertEqual(SampleWidth.cells("abc"), 3)
        XCTAssertEqual(SampleWidth.cells("日本語"), 6)
        XCTAssertEqual(SampleWidth.cells("한글"), 4)
        XCTAssertEqual(SampleWidth.cells("ｆｕｌｌ"), 8)
        XCTAssertEqual(SampleWidth.cells("👍"), 2)
        XCTAssertEqual(SampleWidth.cells("👨‍👩‍👧"), 2, "a joined emoji is one cluster")
        XCTAssertEqual(SampleWidth.cells("🇯🇵"), 2)
        XCTAssertEqual(SampleWidth.cells("❤️"), 2, "made emoji by U+FE0F")
        XCTAssertEqual(SampleWidth.cells("cafe\u{301}"), 4, "a combining mark takes no cell")
        XCTAssertEqual(SampleWidth.cells("a\u{200B}b"), 2)
        XCTAssertEqual(SampleWidth.cells("─❯⠋·…✓"), 6, "the content's marks are one cell")
        XCTAssertEqual(SampleLine("‹g›日本‹/›x").width(80), 5)
    }

    func testWideCharacterWrapsWhole() {
        // 9 cells, then a wide one that does not fit in the last cell.
        let rows = SampleLine("‹g›123456789日本‹/›").split(10)
        XCTAssertEqual(rows.map(\.text), ["123456789", "日本"])
        XCTAssertEqual(rows.map(\.start), [0, 9])
        XCTAssertEqual(rows[1].resume, "\u{1b}[32m", "the second row carries the style")
    }

    func testShellCursorWithWideAndCombiningInput() {
        let sh = SampleShell(cwd: "~")
        let screen = SampleScreen(cols: 20, rows: 6)
        let term = MiniTerminal(cols: 20, rows: 6)
        sh.start(screen)
        term.feed(screen.takeOutput())
        // "~ ❯ " is 4 cells; with "a" the wide characters reach the row's last cell and wrap.
        for text in ["a", "日本語のテキスト", "cafe\u{301}", "👍", "👨‍👩‍👧", "🇯🇵", "\u{7f}", "x"] {
            sh.input(SampleKey.parse(text), screen)
            term.feed(screen.takeOutput())
            XCTAssertEqual(term.text, screen.text(trim: true), "after typing \(text.debugDescription)")
            XCTAssertEqual(term.cursorAfterLastGlyph, true, "cursor misplaced after \(text.debugDescription): \(term.cursor)")
        }
        sh.input(SampleKey.parse("\r"), screen)
        term.feed(screen.takeOutput())
        XCTAssertEqual(term.text, screen.text(trim: true))
    }

    func testLiveTallerThanTheScreenStaysOnIt() {
        let screen = SampleScreen(cols: 20, rows: 5)
        let term = MiniTerminal(cols: 20, rows: 5)
        func check(_ why: String) {
            term.feed(screen.takeOutput())
            XCTAssertEqual(term.text, screen.text(trim: true), why)
        }
        screen.update(commit: [SampleLine("one"), SampleLine("two")], live: [SampleLine("› ")], cursor: (0, 2))
        check("first draw")
        // A question taller than the pane, the cursor in its input box near the bottom.
        let question = (1...6).map { SampleLine("‹b›choice \($0)‹/›") } + [.rule(), SampleLine("‹c››‹/› "), .rule()]
        screen.update(live: question, cursor: (7, 2))
        check("tall live part")
        XCTAssertEqual(term.cursor.y, 3, "the cursor is on the input line")
        XCTAssertEqual(term.cursor.x, 2)
        // Answered: the question goes, and none of it is left above.
        screen.update(commit: [SampleLine("answered")], live: [SampleLine("› ")], cursor: (0, 2))
        check("after the answer")
        XCTAssertFalse(term.text.contains("choice"), term.text)
        // A long input in a tiny pane: one line of many rows.
        let long = String(repeating: "word ", count: 30)
        screen.update(live: [SampleLine("› " + long)], cursor: (0, 2 + long.count))
        check("long input")
        screen.update(live: [SampleLine("› ")], cursor: (0, 2))
        check("input cleared")
        XCTAssertFalse(term.text.contains("word"), term.text)
        // The cursor above the bottom rows: the rows shown follow it.
        screen.update(live: question, cursor: (0, 3))
        check("cursor at the top")
        XCTAssertEqual(term.cursor.y, 0)
        screen.update(commit: [SampleLine("done")], live: [SampleLine("› ")], cursor: (0, 2))
        check("after the cursor at the top")
        screen.redraw()
        check("whole screen drawn again")
    }

    func testAgentInATinyPane() {
        let agent = SampleContent.webAppAgent()
        let screen = SampleScreen(cols: 20, rows: 5)
        let term = MiniTerminal(cols: 20, rows: 5)
        agent.start(screen)
        term.feed(screen.takeOutput())
        var ticks = 0
        while agent.animating, ticks < 1000 {
            agent.tick(screen)
            term.feed(screen.takeOutput())
            XCTAssertEqual(term.text, screen.text(trim: true), "tick \(ticks)")
            ticks += 1
        }
        XCTAssertEqual(agent.status?.state, "blocked")
        agent.input(SampleKey.parse("日本"), screen)
        term.feed(screen.takeOutput())
        XCTAssertEqual(term.text, screen.text(trim: true))
        XCTAssertEqual(term.cursorAfterLastGlyph(before: "本"), true, "\(term.cursor)")
        agent.input(SampleKey.parse("\u{15}1"), screen)
        while agent.animating {
            agent.tick(screen)
            term.feed(screen.takeOutput())
            XCTAssertEqual(term.text, screen.text(trim: true))
        }
        XCTAssertEqual(agent.status?.state, "done")
    }
}

/// Just enough of a terminal to read the sample screen's output: printing with autowrap and
/// wide characters (as `SampleWidth` measures them), CR, LF with scrollback, cursor up and
/// right, erase below, clear screen and scrollback. Styles and cursor visibility are skipped.
@MainActor
final class MiniTerminal {
    /// A cell: nil is blank, "" the second half of a wide character or a cell skipped by one.
    private typealias Row = (cells: [String?], wrapped: Bool)
    let cols: Int, rows: Int
    private var screen: [Row]
    private var scrollback: [Row] = []
    private(set) var cursor = (x: 0, y: 0)
    private var pendingWrap = false
    /// Where the last character printed ends, and what it was.
    private var last: (x: Int, y: Int, ch: Character)?

    init(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
        screen = Array(repeating: (Array(repeating: nil, count: cols), false), count: rows)
    }

    func feed(_ bytes: [UInt8]) {
        let chars = Array(String(decoding: bytes, as: UTF8.self))
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\r":
                cursor.x = 0
                pendingWrap = false
            case "\n", "\r\n":
                if c == "\r\n" { cursor.x = 0 }
                pendingWrap = false
                lineFeed()
            case "\u{1b}":
                i += 1
                guard i < chars.count, chars[i] == "[" else { break }
                var params = ""
                i += 1
                while i < chars.count, !(chars[i].isLetter) {
                    params.append(chars[i])
                    i += 1
                }
                guard i < chars.count else { break }
                csi(params, chars[i])
            default:
                put(c)
            }
            i += 1
        }
    }

    private func csi(_ params: String, _ final: Character) {
        let n = max(Int(params) ?? 1, 1)
        switch final {
        case "A":
            cursor.y = max(cursor.y - n, 0)
            pendingWrap = false
        case "C":
            cursor.x = min(cursor.x + n, cols - 1)
            pendingWrap = false
        case "H":
            cursor = (0, 0)
            pendingWrap = false
        case "J":
            switch params {
            case "2": for y in 0..<rows { screen[y] = blankRow }
            case "3": scrollback = []
            default:
                for x in cursor.x..<cols { screen[cursor.y].cells[x] = nil }
                screen[cursor.y].wrapped = false
                for y in (cursor.y + 1)..<max(rows, cursor.y + 1) { screen[y] = blankRow }
            }
        default:
            break  // styles, cursor visibility
        }
    }

    private var blankRow: Row { (Array(repeating: nil, count: cols), false) }

    private func lineFeed() {
        if cursor.y == rows - 1 {
            scrollback.append(screen.removeFirst())
            screen.append(blankRow)
        } else {
            cursor.y += 1
        }
    }

    private func put(_ c: Character) {
        let w = SampleWidth.cells(c)
        if w == 0 {
            // Joins the character before it.
            let x = pendingWrap ? cols - 1 : max(cursor.x - 1, 0)
            screen[cursor.y].cells[x] = (screen[cursor.y].cells[x] ?? " ") + String(c)
            return
        }
        if pendingWrap || cursor.x + w > cols {
            if !pendingWrap { for x in cursor.x..<cols { screen[cursor.y].cells[x] = "" } }
            screen[cursor.y].wrapped = true
            cursor.x = 0
            pendingWrap = false
            lineFeed()
        }
        screen[cursor.y].cells[cursor.x] = String(c)
        if w == 2 { screen[cursor.y].cells[cursor.x + 1] = "" }
        cursor.x += w
        last = (cursor.x, cursor.y, c)
        if cursor.x >= cols {
            cursor.x = cols - 1
            pendingWrap = true
        }
    }

    /// Scrollback and screen as lines, wrapped rows joined, trailing blanks trimmed.
    var text: String {
        var lines: [String] = []
        var joining = false
        for row in scrollback + screen {
            let s = row.cells.map { $0 ?? " " }.joined()
            if joining { lines[lines.count - 1] += s } else { lines.append(s) }
            joining = row.wrapped
        }
        let trimmed = lines.map { String($0.reversed().drop(while: { $0 == " " }).reversed()) }
        return trimmed.reversed().drop(while: \.isEmpty).reversed().joined(separator: "\n")
    }

    /// Whether the cursor sits right after the last character printed (on its last cell when
    /// that ends a row).
    var cursorAfterLastGlyph: Bool {
        guard let last else { return false }
        return cursor.y == last.y && cursor.x == min(last.x, cols - 1)
    }

    /// Whether the cursor sits right after the last `ch` printed on the cursor's row.
    func cursorAfterLastGlyph(before ch: Character) -> Bool {
        let row = screen[cursor.y].cells
        guard let x = row.lastIndex(where: { $0 == String(ch) }) else { return false }
        return cursor.x == min(x + SampleWidth.cells(ch), cols - 1)
    }
}
