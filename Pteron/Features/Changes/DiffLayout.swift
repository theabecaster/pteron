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
    private(set) var tops: [CGFloat]
    /// The room for comments under a line, by line.
    private(set) var notes: [Int: CGFloat] = [:]
    /// The lines that aren't plain, as they are drawn. A plain line wraps every `columns` characters.
    private let wrapped: [Int: Wrapped]
    /// Both line endings are in the diff, so CR LF is shown.
    let showsReturns: Bool

    private struct Wrapped {
        var text: String
        /// Where its rows start, in UTF-16 units.
        var starts: [Int]
    }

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
        var tops: [CGFloat] = [0], wrapped: [Int: Wrapped] = [:], y: CGFloat = 0
        tops.reserveCapacity(lines.count + 1)
        for (i, line) in lines.enumerated() {
            if i % 128 == 0, Task.isCancelled { return nil }
            let rows: Int
            if Self.isGrid(line, showsReturns: showsReturns) {
                rows = max(1, (Self.expandTabs(line.text).utf8.count + columns - 1) / columns)
            } else {
                let text = Self.shown(line, showsReturns: showsReturns, advance: advance, attributes: attributes)
                let starts = Self.wrap(text, room: room, attributes: attributes)
                rows = starts.count
                wrapped[i] = Wrapped(text: text, starts: starts)
            }
            y += CGFloat(rows) * rowHeight + 2 * Self.padding(line)
            tops.append(y)
        }
        self.tops = tops
        self.wrapped = wrapped
    }

    /// The same lines with this much room for comments under them.
    func with(notes: [Int: CGFloat]) -> DiffLayout {
        var new = self
        new.notes = notes
        var y: CGFloat = 0
        for i in lines.indices {
            y += textHeight(of: i) + (notes[i] ?? 0)
            new.tops[i + 1] = y
        }
        return new
    }

    // MARK: Reading it

    func height(of i: Int) -> CGFloat { tops[i + 1] - tops[i] }
    /// Without the comments under it.
    func textHeight(of i: Int) -> CGFloat { height(of: i) - (notes[i] ?? 0) }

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
        let text = wrapped[i]?.text ?? Self.expandTabs(lines[i].text)
        let units = text.utf16
        let starts = wrapped[i]?.starts ?? Array(stride(from: 0, to: units.count, by: columns))
        guard starts.count > 1 else { return [text] }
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
    private static func shown(_ line: DiffLine, showsReturns: Bool, advance: CGFloat, attributes: CFDictionary) -> String {
        var text = line.text
        if line.isCut { text = start(of: line) + "…" }
        if !line.isPlain { text = VisibleText.clean(text) }
        if text.utf8.contains(0x09) {
            text = line.isPlain ? expandTabs(text) : expandTabs(text, advance: advance, attributes: attributes)
        }
        if showsReturns, line.hasReturn { text += "␍" }
        return text
    }

    /// What the app shows of a very long line.
    static func start(of line: DiffLine) -> String {
        guard line.isCut else { return line.text }
        let end = line.text.utf16.index(line.text.startIndex, offsetBy: DiffLine.longest)
        // Not inside a character.
        return String(line.text[..<line.text.rangeOfComposedCharacterSequence(at: end).lowerBound])
    }

    /// Whether every character of the shown text is one column of the font.
    func isGrid(_ line: DiffLine) -> Bool { Self.isGrid(line, showsReturns: showsReturns) }

    private static func isGrid(_ line: DiffLine, showsReturns: Bool) -> Bool {
        line.isPlain && !line.isCut && !(showsReturns && line.hasReturn)
    }

    /// Spaces up to the next tab stop, in text where every character is one column.
    private static func expandTabs(_ text: String) -> String {
        guard text.utf8.contains(0x09) else { return text }
        var out: [UInt8] = []
        for c in text.utf8 {
            if c == 0x09 { out.append(contentsOf: repeatElement(0x20, count: tab - out.count % tab)) } else { out.append(c) }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The same where characters have other widths (漢, an emoji): as many spaces as end nearest to
    /// the stop, by how wide the text before them is drawn.
    private static func expandTabs(_ text: String, advance: CGFloat, attributes: CFDictionary) -> String {
        let parts = text.split(separator: "\t", omittingEmptySubsequences: false)
        let stop = CGFloat(tab) * advance
        var out = "", x: CGFloat = 0
        for (i, part) in parts.enumerated() {
            out += part
            guard i < parts.count - 1 else { break }
            if !part.isEmpty, let string = CFAttributedStringCreate(nil, String(part) as CFString, attributes) {
                x += CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(string), nil, nil, nil))
            }
            var n = ((stop - x.truncatingRemainder(dividingBy: stop)) / advance).rounded()
            // Less than half a space before a stop is on it: one space would end past it.
            if n < 1 { n = CGFloat(tab) }
            out += String(repeating: " ", count: Int(n))
            x += n * advance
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
