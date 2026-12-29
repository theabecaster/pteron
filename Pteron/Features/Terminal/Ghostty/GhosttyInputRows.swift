import Foundation
import GhosttyVt

/// The rows of a pane's screen and its cursor: where a program that takes input shows what was just
/// typed.
enum GhosttyInputRows {
    /// For a pane that has no terminal here. `vt`: what the server's terminal writes for itself
    /// (`terminal.format` as `vt`, not trimmed, with the cursor), whole or from the start of any row
    /// above the screen. Nil when it can't be drawn.
    static func read(vt: String, cols: Int, rows: Int) -> ScreenRows? {
        guard cols > 1, rows > 0, let c = UInt16(exactly: cols), let r = UInt16(exactly: rows) else { return nil }
        var made: GhosttyTerminal?
        guard ghostty_terminal_new(nil, &made, c, r) == GHOSTTY_SUCCESS, let t = made else { return nil }
        defer { ghostty_terminal_free(t) }
        // As the server's terminal joins characters (`GhosttyCore`).
        var clustering = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2027, false), value: true)
        ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &clustering)
        let bytes = Array(vt.utf8)
        bytes.withUnsafeBufferPointer { ghostty_terminal_vt_write(t, $0.baseAddress, $0.count) }
        return read(t)
    }

    /// The active area of `t`. The caller has it to itself. With `mark`, the rows above the nearest one at
    /// the cursor or over it that begins with that character are left empty; nil when there is none.
    static func read(_ t: GhosttyTerminal, downFrom mark: UInt32? = nil) -> ScreenRows? {
        var c: UInt16 = 0, r: UInt16 = 0
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_COLS, &c)
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_ROWS, &r)
        var x: UInt16 = 0, y: UInt16 = 0, wrap = false
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x)
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y)
        // Behind a row's last cell the cursor stands on that cell.
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &wrap)
        let width = wrap ? x + 1 : x
        var top: UInt16 = 0
        if let mark {
            guard let found = (0...y).last(where: { scalar(t, 0, $0) == mark }) else { return nil }
            top = found
        }
        // Row by row, so that a blank one is never left out.
        var lines = [String](repeating: "", count: Int(top))
        for row in top..<r {
            guard let line = text(t, row: row, from: 0, to: c) else { return nil }
            lines.append(line)
        }
        guard let before = text(t, row: y, from: 0, to: width), let after = text(t, row: y, from: width, to: c) else { return nil }
        return ScreenRows(rows: lines, row: Int(y), before: before, after: after, hint: isFaint(t, row: y, from: width + 1, to: c))
    }

    private static func scalar(_ t: GhosttyTerminal, _ x: UInt16, _ y: UInt16) -> UInt32? {
        var raw: GhosttyCell = 0, scalar: UInt32 = 0
        guard var cell = ref(t, x, y), ghostty_grid_ref_cell(&cell, &raw) == GHOSTTY_SUCCESS else { return nil }
        ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CODEPOINT, &scalar)
        return scalar
    }

    /// Every cell of a row with a character in it, from `start` up to `end`, is drawn faint, and there is one.
    private static func isFaint(_ t: GhosttyTerminal, row: UInt16, from start: UInt16, to end: UInt16) -> Bool {
        var any = false
        for x in start..<max(start, end) {
            var raw: GhosttyCell = 0, scalar: UInt32 = 0, style = GhosttyStyle()
            guard var cell = ref(t, x, row), ghostty_grid_ref_cell(&cell, &raw) == GHOSTTY_SUCCESS else { return false }
            ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CODEPOINT, &scalar)
            if scalar == 0 || scalar == 0x20 { continue }
            guard ghostty_grid_ref_style(&cell, &style) == GHOSTTY_SUCCESS, style.flags & faint != 0 else { return false }
            any = true
        }
        return any
    }

    /// `GHOSTTY_STYLE_FLAG_FAINT`, a cast macro Swift doesn't import.
    private static let faint: UInt16 = 1 << 2

    private static func ref(_ t: GhosttyTerminal, _ x: UInt16, _ y: UInt16) -> GhosttyGridRef? {
        var p = GhosttyPoint()
        p.tag = GHOSTTY_POINT_TAG_ACTIVE
        p.value.coordinate = GhosttyPointCoordinate(x: x, y: UInt32(y))
        var ref = GhosttyGridRef()
        return ghostty_terminal_grid_ref(t, p, &ref) == GHOSTTY_SUCCESS ? ref : nil
    }

    /// The plain text of a row's cells from `start` up to `end`, without the spaces at its end.
    private static func text(_ t: GhosttyTerminal, row: UInt16, from start: UInt16, to end: UInt16) -> String? {
        guard start < end else { return "" }
        return text(t, from: (start, row), to: (end - 1, row))?.trimmingCharacters(in: .newlines)
    }

    /// The plain text from one of the screen's cells to another.
    private static func text(_ t: GhosttyTerminal, from first: (x: UInt16, y: UInt16), to last: (x: UInt16, y: UInt16)) -> String? {
        guard let start = ref(t, first.x, first.y), let end = ref(t, last.x, last.y) else { return nil }
        var selection = GhosttySelection(start: start, end: end, rectangle: false)
        var made: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &made, t) == GHOSTTY_SUCCESS, let formatter = made else { return nil }
        defer { ghostty_formatter_free(formatter) }
        // Plain text, trimmed: the formatter's defaults.
        guard ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection) == GHOSTTY_SUCCESS else { return nil }
        var out: UnsafeMutablePointer<UInt8>?
        var count = 0
        guard ghostty_formatter_format_alloc(formatter, nil, &out, &count) == GHOSTTY_SUCCESS else { return nil }
        guard let out else { return "" }
        defer { ghostty_free(nil, out, count) }
        return String(decoding: UnsafeBufferPointer(start: out, count: count), as: UTF8.self)
    }
}
