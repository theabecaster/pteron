import Foundation
import GhosttyVt

/// The rows of a pane's screen from its top to the cursor, the last one cut before it: where a
/// program that takes input shows what was just typed. For a pane that has no terminal here.
enum GhosttyInputRows {
    /// `vt`: what the server's terminal writes for itself (`terminal.format` as `vt`, not trimmed,
    /// with the cursor), whole or from the start of any row above the screen. Nil when it can't
    /// be drawn.
    static func read(vt: String, cols: Int, rows: Int) -> [String]? {
        guard cols > 1, rows > 0, let c = UInt16(exactly: cols), let r = UInt16(exactly: rows) else { return nil }
        var made: GhosttyTerminal?
        guard ghostty_terminal_new(nil, &made, c, r) == GHOSTTY_SUCCESS, let t = made else { return nil }
        defer { ghostty_terminal_free(t) }
        // As the server's terminal joins characters (`GhosttyCore`).
        var clustering = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2027, false), value: true)
        ghostty_terminal_set(t, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &clustering)
        let bytes = Array(vt.utf8)
        bytes.withUnsafeBufferPointer { ghostty_terminal_vt_write(t, $0.baseAddress, $0.count) }

        var x: UInt16 = 0, y: UInt16 = 0, wrap = false
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x)
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y)
        // Behind a row's last cell the cursor stands on that cell.
        ghostty_terminal_get(t, GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP, &wrap)
        let width = wrap ? x + 1 : x
        var lines: [String] = []
        if width > 0 || y > 0 {
            guard let text = width > 0 ? text(t, to: (width - 1, y)) : text(t, to: (c - 1, y - 1)) else { return nil }
            lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        }
        // Blank rows at the end are left out of the text.
        while lines.count <= Int(y) { lines.append("") }
        return lines.count == Int(y) + 1 ? lines : nil
    }

    /// The plain text from the screen's first cell to `last`, one line a row.
    private static func text(_ t: GhosttyTerminal, to last: (x: UInt16, y: UInt16)) -> String? {
        func ref(_ x: UInt16, _ y: UInt16) -> GhosttyGridRef? {
            var p = GhosttyPoint()
            p.tag = GHOSTTY_POINT_TAG_ACTIVE
            p.value.coordinate = GhosttyPointCoordinate(x: x, y: UInt32(y))
            var ref = GhosttyGridRef()
            return ghostty_terminal_grid_ref(t, p, &ref) == GHOSTTY_SUCCESS ? ref : nil
        }
        guard let start = ref(0, 0), let end = ref(last.x, last.y) else { return nil }
        var selection = GhosttySelection(start: start, end: end, rectangle: false)
        var made: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &made, t) == GHOSTTY_SUCCESS, let formatter = made else { return nil }
        defer { ghostty_formatter_free(formatter) }
        // Plain text, trimmed, a line for each row: the formatter's defaults.
        guard ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection) == GHOSTTY_SUCCESS else { return nil }
        var out: UnsafeMutablePointer<UInt8>?
        var count = 0
        guard ghostty_formatter_format_alloc(formatter, nil, &out, &count) == GHOSTTY_SUCCESS else { return nil }
        guard let out else { return "" }
        defer { ghostty_free(nil, out, count) }
        return String(decoding: UnsafeBufferPointer(start: out, count: count), as: UTF8.self)
    }
}
