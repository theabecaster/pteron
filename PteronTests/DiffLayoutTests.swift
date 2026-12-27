import CoreText
import Foundation
import RexKit
import Testing
import UIKit
@testable import Pteron

/// How a diff wraps, held against what Core Text makes of each row when it is drawn.
struct DiffLayoutTests {
    static func added(_ lines: [String]) throws -> ParsedDiff {
        try #require(DiffParser.parse("@@ -0,0 +1,\(lines.count) @@\n" + lines.map { "+\($0)\n" }.joined()))
    }

    private func layout(_ lines: [String], width: CGFloat = 390, fontSize: CGFloat = 12) throws -> DiffLayout {
        try #require(DiffLayout(Self.added(lines), width: width, fontSize: fontSize))
    }

    /// Nothing is lost, every row fits its width, and each line's height is its rows.
    private func check(_ l: DiffLayout) {
        let font = RexFont.ui(l.fontSize), attributes = DiffLayout.attributes(font)
        let room = CGFloat(l.columns) * DiffLayout.advance(font)
        // Where not even the fewest columns fit, the cell's edge cuts them: never fewer in a row.
        #expect(room <= l.width - l.textX || l.columns == DiffLayout.fewestColumns)
        for (i, line) in l.lines.enumerated() {
            let rows = l.rows(of: i)
            let shown = line.isCut ? DiffLayout.start(of: line) + "…" : VisibleText.clean(line.text)
            #expect(rows.joined().filter { $0 != " " } == shown.filter { $0 != " " && $0 != "\t" }, "all of it, but for how wide the tabs are")
            #expect(abs(l.height(of: i) - CGFloat(rows.count) * l.rowHeight - 2 * DiffLayout.padding(line)) < 0.01)
            for row in rows {
                let string = CFAttributedStringCreate(nil, row as CFString, attributes)!
                let wide = CTLineGetTypographicBounds(CTLineCreateWithAttributedString(string), nil, nil, nil)
                #expect(wide <= Double(room) + 0.5, "\(row)")
            }
        }
    }

    static let mixed = ["", "let a = 1", String(repeating: "abcdefghi ", count: 30), "\tif x {\treturn\t}", String(repeating: "\t", count: 40),
                        String(repeating: "漢字かな", count: 40), "\tabc漢\t字\t" + String(repeating: "mixed 混ぜ ", count: 30),
                        String(repeating: "👩‍💻🇪🇸e\u{301}", count: 40), String(repeating: "مرحبا بالعالم ", count: 20),
                        "a\u{202E}b", String(repeating: "x", count: 5000), String(repeating: "漢", count: 5000)]

    @Test(arguments: [CGFloat(60), 320, 390, 951], [CGFloat(9), 12, 24])
    func everyRowFitsAndNothingIsLost(width: CGFloat, fontSize: CGFloat) throws {
        let l = try layout(Self.mixed, width: width, fontSize: fontSize)
        #expect((l.columns == DiffLayout.fewestColumns) == (width == 60))
        check(l)
    }

    @Test func aPlainLineWrapsAtTheColumn() throws {
        let probe = try layout(["x"])
        let n = probe.columns
        let l = try layout([n, n + 1, 2 * n, 2 * n + 1].map { String(repeating: "x", count: $0) })
        #expect((1...4).map { l.rows(of: $0).count } == [1, 2, 2, 3])
        #expect(l.rows(of: 2).map(\.count) == [n, 1])
    }

    @Test func tabsGoToTheNextStop() throws {
        let l = try layout(["\ta", "ab\tc", "abcd\te", "é\tx"])
        #expect((1...4).map { l.rows(of: $0)[0] } == ["    a", "ab  c", "abcd    e", "é   x"])
    }

    /// After characters of other widths a tab still ends where the plain lines above it do.
    @Test(arguments: ["漢\tx", "漢字\tx", "👩‍💻\tx", "aé漢\tx", "漢字かな\tx"])
    func tabsAfterWideCharactersEndAtAStop(text: String) throws {
        let l = try layout([text])
        let row = l.rows(of: 1)[0], font = RexFont.ui(12)
        let string = CFAttributedStringCreate(nil, String(row.dropLast()) as CFString, DiffLayout.attributes(font))!
        let wide = CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(string), nil, nil, nil))
        let stop = DiffLayout.advance(font) * CGFloat(DiffLayout.tab), off = wide.remainder(dividingBy: stop)
        #expect(abs(off) <= DiffLayout.advance(font) / 2 + 0.01, "a space is the smallest step")
        #expect(row.dropLast().last == " ")
    }

    @Test func commentsTakeRoomUnderTheirLine() throws {
        let plain = try layout(["a", "b", "c"]), l = plain.with(notes: [2: 40])
        #expect(l.textHeight(of: 2) == plain.height(of: 2) && l.height(of: 2) == plain.height(of: 2) + 40)
        #expect(l.tops[2] == plain.tops[2] && l.tops[3] == plain.tops[3] + 40)
        #expect(l.line(at: l.tops[3] - 1) == 2)
        #expect(l.with(notes: [:]).tops == plain.tops)
    }

    @Test func hiddenCharactersShow() throws {
        let l = try layout(["a\u{202E}b\u{200B}c👩‍💻"])
        #expect(l.rows(of: 1) == ["a\u{FFFD}b\u{FFFD}c👩‍💻"])
        #expect(DiffSpeech.label(l.lines[1]) == "Added, line 1, a\u{FFFD}b\u{FFFD}c👩‍💻")
    }

    @Test func aVeryLongLineIsCutBetweenCharacters() throws {
        let l = try layout([String(repeating: "x", count: DiffLine.longest - 1) + "👩‍💻yy"])
        #expect(l.rows(of: 1).joined() == String(repeating: "x", count: DiffLine.longest - 1) + "…")
        #expect(DiffSpeech.label(l.lines[1]).hasSuffix("x, the rest isn't shown"))
        #expect(DiffSpeech.label(l.lines[1]).count < DiffLine.longest + 60)
    }

    @Test func lineEndingsShowOnlyWhenTheyDiffer() throws {
        let same = try #require(DiffParser.parse("@@ -1 +1 @@\n-a\r\n+b\r\n"))
        let mixed = try #require(DiffParser.parse("@@ -1 +1 @@\n-a\r\n+a\n"))
        #expect(DiffLayout(same, width: 390, fontSize: 12)?.rows(of: 1) == ["a"])
        #expect(DiffLayout(mixed, width: 390, fontSize: 12)?.rows(of: 1) == ["a␍"])
        #expect(DiffLayout(mixed, width: 390, fontSize: 12)?.rows(of: 2) == ["a"])
        #expect(DiffSpeech.label(mixed.lines[1], showsReturns: true) == "Removed, line 1, a, ends with a carriage return")
    }

    @Test func theLineAtAHeight() throws {
        let l = try layout(["a", String(repeating: "b", count: 200), "c"])
        #expect(l.line(at: -50) == 0)
        for i in 0..<4 {
            #expect(l.line(at: l.tops[i]) == i)
            #expect(l.line(at: l.tops[i + 1] - 0.5) == i)
        }
        #expect(l.line(at: l.height + 500) == 3)
        #expect(DiffLayout(ParsedDiff(lines: []), width: 390, fontSize: 12)?.line(at: 0) == nil)
    }

    @Test func aCancelledLayoutStops() async throws {
        let diff = try Self.added(["a"])
        let made = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return DiffLayout(diff, width: 390, fontSize: 12) == nil
        }
        #expect(await made.value)
    }
}
