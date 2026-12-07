import Foundation

/// One line of a sample pane, in a small markup of our own: `‹g›text‹/›` is green text. The
/// tags are `‹b›` bold, `‹d›` dim, `‹r›` red, `‹g›` green, `‹y›` yellow, `‹u›` blue, `‹m›`
/// magenta, `‹c›` cyan, `‹k›` gray, and `‹/›` resets. Every other character is one cell wide:
/// the authored content keeps to ASCII, box drawing, braille and a few marks that are.
struct SampleLine: Equatable, Sendable {
    /// The line with its tags.
    let markup: String
    /// A line of `fill`, as wide as the pane, in the markup's style.
    let fill: Character?

    init(_ markup: String) {
        self.markup = markup
        fill = nil
    }

    /// A rule across the whole pane.
    static func rule(_ style: String = "‹k›", _ char: Character = "─") -> SampleLine {
        SampleLine(style: style, fill: char)
    }

    private init(style: String, fill: Character) {
        markup = style
        self.fill = fill
    }

    static let blank = SampleLine("")

    /// The line as the terminal shows it at `cols`: escape sequences and text, ending in a reset.
    func vt(_ cols: Int) -> String {
        let body = Self.vt(markup)
        guard let fill else { return body + "\u{1b}[0m" }
        return body + String(repeating: fill, count: max(cols, 1)) + "\u{1b}[0m"
    }

    /// Plain text, as `format` `text` reads it.
    func text(_ cols: Int) -> String {
        let body = Self.strip(markup)
        guard let fill else { return body }
        return body + String(repeating: fill, count: max(cols, 1))
    }

    /// How many cells it takes at `cols`.
    func width(_ cols: Int) -> Int { fill != nil ? max(cols, 1) : Self.strip(markup).unicodeScalars.count }

    /// How many rows it takes at `cols`, wrapped as the terminal wraps it.
    func rows(_ cols: Int) -> Int {
        let w = width(cols)
        return w == 0 ? 1 : (w + cols - 1) / cols
    }

    private static let codes: [String: String] = [
        "b": "1", "d": "2", "r": "31", "g": "32", "y": "33", "u": "34", "m": "35", "c": "36", "k": "90", "/": "0",
    ]

    static func vt(_ markup: String) -> String {
        guard markup.contains("‹") else { return markup }
        var out = ""
        var i = markup.startIndex
        while i < markup.endIndex {
            let ch = markup[i]
            if ch == "‹", let close = markup[i...].firstIndex(of: "›"),
               let code = codes[String(markup[markup.index(after: i)..<close])] {
                out += "\u{1b}[\(code)m"
                i = markup.index(after: close)
            } else {
                out.append(ch)
                i = markup.index(after: i)
            }
        }
        return out
    }

    static func strip(_ markup: String) -> String {
        guard markup.contains("‹") else { return markup }
        var out = ""
        var i = markup.startIndex
        while i < markup.endIndex {
            let ch = markup[i]
            if ch == "‹", let close = markup[i...].firstIndex(of: "›"), codes[String(markup[markup.index(after: i)..<close])] != nil {
                i = markup.index(after: close)
            } else {
                out.append(ch)
                i = markup.index(after: i)
            }
        }
        return out
    }
}

/// The screen of a sample pane, kept as lines rather than cells: what scrolled by (`history`,
/// which includes what is on screen above the live part) and a live part at the bottom that is
/// drawn again in place (a prompt and what is typed, a spinner, an agent's input box).
///
/// Every change writes the escape sequences that make a terminal show the new state, into
/// `output`; `render()` writes the whole state at once, for `terminal.format` and after a
/// resize. Both wrap lines the same way, so the two agree: the pane's stream can go on after a
/// screen read with no seam.
@MainActor
final class SampleScreen {
    private(set) var cols: Int
    private(set) var rows: Int
    private(set) var history: [SampleLine] = []
    private(set) var live: [SampleLine] = []
    /// Where the cursor sits in the live part (line, cell); nil hides it.
    private(set) var cursor: (line: Int, col: Int)?
    /// Rows from the top of the live part down to where the cursor is now.
    private var cursorRow = 0
    private var cursorShown = true
    /// What was written and not yet sent.
    private(set) var output: [UInt8] = []

    /// The most history kept: a screen read stays far under its 64 KiB.
    static let historyLimit = 240

    init(cols: Int, rows: Int) {
        self.cols = max(cols, 2)
        self.rows = max(rows, 2)
    }

    /// Takes what was written since the last call.
    func takeOutput() -> [UInt8] {
        defer { output = [] }
        return output
    }

    /// Adds `commit` above the live part and draws `live` in its place.
    func update(commit: [SampleLine] = [], live newLive: [SampleLine], cursor newCursor: (line: Int, col: Int)?) {
        var s = "\r"
        if cursorRow > 0 { s += "\u{1b}[\(cursorRow)A" }
        s += "\u{1b}[0m\u{1b}[J"
        for l in commit { s += l.vt(cols) + "\r\n" }
        history += commit
        if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
        live = newLive
        cursor = newCursor
        s += drawLive()
        write(s)
    }

    /// Clears the screen and its scrollback, then draws `live` at the top.
    func clear(live newLive: [SampleLine], cursor newCursor: (line: Int, col: Int)?) {
        history = []
        live = newLive
        cursor = newCursor
        write("\u{1b}[0m\u{1b}[H\u{1b}[2J\u{1b}[3J" + drawLive())
    }

    /// A new grid size. The caller sends `render()` after it.
    func resize(cols c: Int, rows r: Int) {
        cols = max(c, 2)
        rows = max(r, 2)
    }

    /// The whole screen, with the newest history, as escape sequences: what `terminal.format`
    /// (`vt`) answers and what a resize redraws with. It clears what the terminal had.
    func render() -> String {
        var s = "\u{1b}[0m\u{1b}[H\u{1b}[2J\u{1b}[3J"
        for l in history { s += l.vt(cols) + "\r\n" }
        cursorShown = !(cursor == nil)
        s += cursorShown ? "\u{1b}[?25h" : "\u{1b}[?25l"
        s += drawLive(togglesCursor: false)
        return s
    }

    /// Writes `render()` as output.
    func redraw() { write(render()) }

    /// The screen as plain text, history first (`terminal.format` `text`).
    func text(trim: Bool) -> String {
        let all = (history + live).map { $0.text(cols) }
        let lines = trim ? all.map { String($0.reversed().drop(while: { $0 == " " }).reversed()) } : all
        return lines.joined(separator: "\n")
    }

    private func write(_ s: String) { output += Array(s.utf8) }

    /// Draws the live part from the row the cursor is on, which must be its top, and leaves the
    /// cursor where `cursor` says (`cursorRow`).
    private func drawLive(togglesCursor: Bool = true) -> String {
        var s = ""
        for (i, l) in live.enumerated() {
            s += l.vt(cols)
            if i < live.count - 1 { s += "\r\n" }
        }
        let heights = live.map { $0.rows(cols) }
        let atRow = max(heights.reduce(0, +) - 1, 0)
        cursorRow = atRow
        if let cursor, cursor.line < live.count {
            var row = heights.prefix(cursor.line).reduce(0, +) + cursor.col / cols
            var col = cursor.col % cols
            // At the very end of a row that is full, the cursor stays on that row's last cell.
            if row >= heights.prefix(cursor.line + 1).reduce(0, +) {
                row -= 1
                col = cols - 1
            }
            s += "\r"
            if atRow > row { s += "\u{1b}[\(atRow - row)A" }
            if col > 0 { s += "\u{1b}[\(col)C" }
            cursorRow = row
        }
        if togglesCursor {
            let shown = cursor != nil
            if shown != cursorShown {
                cursorShown = shown
                s += shown ? "\u{1b}[?25h" : "\u{1b}[?25l"
            }
        }
        return s
    }
}
