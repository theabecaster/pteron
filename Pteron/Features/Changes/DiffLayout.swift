import CoreText
import RexKit
import UIKit

/// Where every line of a diff goes at one width and text size: how it wraps and how tall it is.
/// Computed whole, off the main thread, so the table knows every height before it draws and
/// nothing jumps. A cell draws exactly the rows found here.
struct DiffLayout: Sendable {
    static let tab = 4
    /// Room above and below a `@@` line, which parts two hunks.
    static let hunkPadding: CGFloat = 5
    /// The narrowest column of text, whatever the width.
    static let fewestColumns = 8

    let lines: [DiffLine]
    let width: CGFloat
    let fontSize: CGFloat
    /// Everything left of the text: the number, then the mark.
    let gutter: CGFloat
    let markX: CGFloat
    let textX: CGFloat
    let columns: Int
    let rowHeight: CGFloat
    let ascent: CGFloat
    /// Where each line starts, and after the last one the end.
    let tops: [CGFloat]
    /// Where the rows of a wrapped line that isn't plain start, in UTF-16 units of `shown`. A plain
    /// line wraps every `columns` characters.
    private let breaks: [Int: [Int]]
    /// Both line endings are in the diff, so CR LF is shown.
    private let showsReturns: Bool

    var height: CGFloat { tops.last ?? 0 }

    /// Nil when the task it runs in was cancelled.
    init?(_ diff: ParsedDiff, width: CGFloat, fontSize: CGFloat) {
        let font = RexFont.ui(fontSize)
        let advance = Self.advance(font)
        lines = diff.lines
        self.width = width
        self.fontSize = fontSize
        rowHeight = ceil(font.lineHeight)
        ascent = ceil(font.ascender)
        let digits = String(diff.lines.lazy.compactMap(\.number).max() ?? 0).count
        gutter = ceil(Self.advance(RexFont.ui(Self.numberSize(fontSize))) * CGFloat(max(digits, 2))) + 10
        markX = gutter + 3
        textX = ceil(markX + advance) + 3
        columns = max(Self.fewestColumns, Int((width - textX - 4) / advance))
        let source = diff.lines.filter { $0.kind == .context || $0.kind == .added || $0.kind == .removed }
        showsReturns = source.contains(where: \.hasReturn) && !source.allSatisfy(\.hasReturn)

        let room = CGFloat(columns) * advance
        let attributes = Self.attributes(font)
        var tops: [CGFloat] = [0], breaks: [Int: [Int]] = [:], y: CGFloat = 0
        tops.reserveCapacity(lines.count + 1)
        for (i, line) in lines.enumerated() {
            if i % 128 == 0, Task.isCancelled { return nil }
            let text = Self.shown(line, showsReturns: showsReturns)
            let rows: Int
            if Self.isGrid(line, showsReturns: showsReturns) {
                rows = max(1, (text.utf8.count + columns - 1) / columns)
            } else {
                let starts = Self.wrap(text, room: room, attributes: attributes)
                rows = starts.count
                if rows > 1 { breaks[i] = starts }
            }
            y += CGFloat(rows) * rowHeight + 2 * Self.padding(line)
            tops.append(y)
        }
        self.tops = tops
        self.breaks = breaks
    }

    // MARK: Reading it

    func height(of i: Int) -> CGFloat { tops[i + 1] - tops[i] }

    /// The line at `y`, the nearest one when `y` is outside. Nil in an empty diff.
    func line(at y: CGFloat) -> Int? {
        guard !lines.isEmpty else { return nil }
        var low = 0, high = lines.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if tops[mid] <= y { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The text of line `i` as it is drawn, one string per row.
    func rows(of i: Int) -> [String] {
        let text = Self.shown(lines[i], showsReturns: showsReturns)
        let units = text.utf16
        let starts: [Int]
        if let known = breaks[i] {
            starts = known
        } else if Self.isGrid(lines[i], showsReturns: showsReturns), units.count > columns {
            starts = Array(stride(from: 0, to: units.count, by: columns))
        } else {
            return [text]
        }
        // Walks on from the last index: from the start each time, a long line would cost its square.
        var from = units.startIndex
        return starts.indices.map { r in
            let end = r + 1 < starts.count ? units.index(from, offsetBy: starts[r + 1] - starts[r]) : units.endIndex
            defer { from = end }
            return String(text[from..<end])
        }
    }

    // MARK: Text

    /// The line with tabs as spaces, hidden characters visible, and cut when it is very long.
    static func shown(_ line: DiffLine, showsReturns: Bool = false) -> String {
        var text = line.text
        if line.isCut {
            var end = text.utf16.index(text.startIndex, offsetBy: DiffLine.longest)
            // Not inside a character.
            end = text.rangeOfComposedCharacterSequence(at: end).lowerBound
            text = text[..<end] + "…"
        }
        if !line.isPlain { text = VisibleText.clean(text) }
        if text.utf8.contains(0x09) { text = expandTabs(text) }
        if showsReturns, line.hasReturn { text += "␍" }
        return text
    }

    /// Whether every character of the shown text is one column of the font.
    private static func isGrid(_ line: DiffLine, showsReturns: Bool) -> Bool {
        line.isPlain && !line.isCut && !(showsReturns && line.hasReturn)
    }

    /// Spaces up to the next tab stop. After wide characters the stop is a column or so off; the
    /// wrapping measures the result, so it holds either way.
    private static func expandTabs(_ text: String) -> String {
        var out = "", column = 0
        for c in text {
            if c == "\t" {
                let n = tab - column % tab
                out += String(repeating: " ", count: n)
                column += n
            } else {
                out.append(c)
                column += 1
            }
        }
        return out
    }

    private static func wrap(_ text: String, room: CGFloat, attributes: CFDictionary) -> [Int] {
        guard let string = CFAttributedStringCreate(nil, text as CFString, attributes) else { return [0] }
        let count = CFAttributedStringGetLength(string)
        let setter = CTTypesetterCreateWithAttributedString(string)
        var starts = [0], at = 0
        while at < count {
            at += max(1, CTTypesetterSuggestClusterBreak(setter, at, Double(room)))
            if at < count { starts.append(at) }
        }
        return starts
    }

    static func numberSize(_ fontSize: CGFloat) -> CGFloat { max(8, (fontSize * 0.8).rounded()) }

    static func padding(_ line: DiffLine) -> CGFloat { line.kind == .hunk ? hunkPadding : 0 }

    static func advance(_ font: UIFont) -> CGFloat {
        var glyph = CTFontGetGlyphWithName(font as CTFont, "M" as CFString)
        return CGFloat(CTFontGetAdvancesForGlyphs(font as CTFont, .horizontal, &glyph, nil, 1))
    }

    /// Left to right whatever the text starts with, as a terminal draws it. The color comes from the
    /// context, so one line can be drawn in any.
    static func attributes(_ font: UIFont) -> CFDictionary {
        var direction = CTWritingDirection.leftToRight
        let style = withUnsafeBytes(of: &direction) { bytes in
            var setting = CTParagraphStyleSetting(spec: .baseWritingDirection, valueSize: bytes.count, value: bytes.baseAddress!)
            return CTParagraphStyleCreate(&setting, 1)
        }
        let all: [CFString: Any] = [kCTFontAttributeName: font, kCTParagraphStyleAttributeName: style,
                                    kCTForegroundColorFromContextAttributeName: true, kCTLigatureAttributeName: 0]
        return all as CFDictionary
    }
}
