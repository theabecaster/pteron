import XCTest
@testable import RexKit

/// Comments follow their lines only when that is certain, and only certain ones are sent.
final class ReviewCommentTests: XCTestCase {
    /// A diff of added and context lines, given with their marks, from line `start` of the file.
    private func diff(_ marked: [String], start: Int = 1) throws -> ParsedDiff {
        let old = marked.filter { !$0.hasPrefix("+") }.count, new = marked.filter { !$0.hasPrefix("-") }.count
        let patch = "@@ -\(start),\(old) +\(start),\(new) @@\n" + marked.map { $0 + "\n" }.joined()
        return try XCTUnwrap(DiffParser.parse(patch))
    }

    private func comment(_ d: ParsedDiff, _ rows: ClosedRange<Int>, _ text: String = "Why?") throws -> ReviewComment {
        try XCTUnwrap(ReviewComment(path: "src/b.ts", stamp: "1", diff: d, rows: rows, text: text))
    }

    private let base = [" a", " b", " c", "+retry()", "+done()", " d", " e", " f"]

    // MARK: Anchoring

    func testACommentMovesWithItsLines() throws {
        let c = try comment(diff(base), 4...5)
        let moved = try diff(["+import x", "+import y"] + base, start: 7)
        let r = c.refreshed(diff: moved, stamp: "2")
        XCTAssertEqual(r.state, .current)
        XCTAssertEqual(r.lines.map(\.new), [12, 13])
        XCTAssertEqual(r.rows(in: moved), 6...7)
        XCTAssertEqual(r.stamp, "2")
    }

    func testAnyChangeInOrAroundTheLinesMarksIt() throws {
        let c = try comment(diff(base), 4...5)
        for (at, line) in [(4, "+done(1)"), (3, "+retry() "), (0, " A"), (7, " F"), (5, "+d")] {
            var marked = base
            marked[at] = line
            let r = try c.refreshed(diff: diff(marked), stamp: "2")
            XCTAssertEqual(r.state, .changed(now: "2"), line)
            XCTAssertFalse(r.isSent)
            XCTAssertEqual(r.lines, c.lines, "it keeps what it was made on")
        }
        XCTAssertEqual(c.refreshed(diff: nil, stamp: nil).state, .changed(now: nil))
    }

    func testTheSameLinesTwiceAreNoPlace() throws {
        let c = try comment(diff(base), 4...5)
        XCTAssertEqual(try c.refreshed(diff: diff(base + base), stamp: "2").state, .changed(now: "2"))
    }

    /// The commented copy is gone and the other one is left: the comment must not move to it.
    func testTheOtherCopyIsNotTheLines() throws {
        let c = try comment(diff(base + [" x"] + base), 4...4)
        XCTAssertEqual(try c.refreshed(diff: diff(base), stamp: "2").state, .changed(now: "2"))
        XCTAssertEqual(try c.refreshed(diff: diff(base + [" x"] + base), stamp: "1").state, .current)
    }

    func testLinesWithNoChangeNearThemMayBeThereAgain() throws {
        let far = (0..<6).map { " same\($0)" }
        let c = try comment(diff(far + ["+new"]), 2...2)
        XCTAssertEqual(try c.refreshed(diff: diff(far + ["+other"]), stamp: "2").state, .changed(now: "2"))
    }

    func testALostNewlineIsAChange() throws {
        let c = try comment(diff(["+a", "+b"]), 2...2)
        let now = try XCTUnwrap(DiffParser.parse("@@ -0,0 +1,2 @@\n+a\n+b\n\\ No newline at end of file\n"))
        XCTAssertEqual(c.refreshed(diff: now, stamp: "2").state, .changed(now: "2"))
    }

    func testACutDiffIsNoProof() throws {
        let c = try comment(diff(base), 4...5)
        var cut = try diff(["+x"] + base)
        cut.isComplete = false
        XCTAssertEqual(c.refreshed(diff: cut, stamp: "2").state, .changed(now: "2"))
        XCTAssertEqual(c.refreshed(diff: cut, stamp: "1").state, .current, "the same version needs no search")
    }

    func testTwoSpellingsOfALetterAreAChange() throws {
        let c = try comment(diff(["+caf\u{e9}"]), 1...1)
        XCTAssertEqual(try c.refreshed(diff: diff(["+cafe\u{301}"]), stamp: "2").state, .changed(now: "2"))
    }

    func testKeepingHoldsForTheVersionTheUserSaw() throws {
        var c = try comment(diff(base), 4...5).refreshed(diff: diff([" z"]), stamp: "2")
        c.keep()
        XCTAssertTrue(c.isSent)
        XCTAssertEqual(try c.refreshed(diff: diff([" z"]), stamp: "2").state, .kept(now: "2"))
        XCTAssertEqual(try c.refreshed(diff: diff([" y"]), stamp: "3").state, .changed(now: "3"))
        XCTAssertEqual(try c.refreshed(diff: diff(base), stamp: "1").state, .current, "the lines are back")
    }

    func testNoCommentAcrossHunksOrOnAHeader() throws {
        let d = try XCTUnwrap(DiffParser.parse("@@ -1 +1 @@\n a\n@@ -9 +9 @@\n b\n"))
        XCTAssertNil(ReviewComment(path: "x", stamp: "1", diff: d, rows: 1...3, text: ""))
        XCTAssertNil(ReviewComment(path: "x", stamp: "1", diff: d, rows: 0...1, text: ""))
        XCTAssertNil(ReviewComment(path: "x", stamp: "1", diff: d, rows: 3...4, text: ""))
        XCTAssertNotNil(ReviewComment(path: "x", stamp: "1", diff: d, rows: 3...3, text: ""))
    }

    /// Thousands of like lines, and the one that tells them apart at the end: comparing the lines
    /// again from each start would take millions of steps.
    func testAPlaceIsFoundInOnePass() {
        let wanted = Array(repeating: 0, count: 2500) + [1]
        for (all, place) in [(Array(repeating: 0, count: 5000), nil), (Array(repeating: 0, count: 4000) + [1], 1500),
                             (wanted + wanted, nil), ([2] + wanted + [2], 1)] as [([Int], Int?)] {
            var steps = 0
            let found = OnlyPlace.find(wanted, in: all) { a, b in
                steps += 1
                return a == b
            }
            XCTAssertEqual(found, place)
            XCTAssertLessThanOrEqual(steps, 3 * (wanted.count + all.count))
        }
    }

    /// Against comparing at every start, on short runs of two letters: overlaps and all.
    func testThePlaceIsTheOnlyOne() {
        func words(_ n: Int) -> [[Int]] { (0..<(1 << n)).map { bits in (0..<n).map { bits >> $0 & 1 } } }
        for wanted in (1...4).flatMap(words) {
            for all in words(8) {
                let starts = (0...(all.count - wanted.count)).filter { Array(all[$0..<($0 + wanted.count)]) == wanted }
                XCTAssertEqual(OnlyPlace.find(wanted, in: all, same: ==), starts.count == 1 ? starts[0] : nil)
            }
        }
    }

    func testACommentIsReadBackAsItWas() throws {
        let c = try comment(diff(base), 4...5).refreshed(diff: nil, stamp: nil)
        let back = try JSONDecoder().decode(ReviewComment.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back, c)
        XCTAssertEqual(try back.refreshed(diff: diff(["+import x"] + base), stamp: "2").state, .current, "with the lines around it")
    }

    // MARK: The message

    func testTheMessage() throws {
        let d = try diff([" keep", "-retry(3)", "+const a = load()", "+return a", " end"], start: 41)
        let all = try [comment(d, 3...4, "Handle the error here."), comment(d, 2...2, "Why was this removed?"),
                       comment(d, 1...1, "Fine."), comment(d, 1...3, "Both.\nReally.")]
        XCTAssertEqual(ReviewMessage.text(folder: "~/app", comments: all), """
        Comments on the changes in ~/app:

        1. src/b.ts:42-43 (+)
        > const a = load()
        > return a
        Handle the error here.

        2. src/b.ts:42 (-)
        > retry(3)
        Why was this removed?

        3. src/b.ts:41
        > keep
        Fine.

        4. src/b.ts:41-42 (diff)
        >  keep
        > -retry(3)
        > +const a = load()
        Both.
        Really.
        """)
    }

    func testChangedCommentsStayOutUntilKept() throws {
        var c = try comment(diff(base), 4...4).refreshed(diff: nil, stamp: nil)
        XCTAssertNil(ReviewMessage.text(folder: "~/app", comments: [c]))
        c.keep()
        XCTAssertEqual(ReviewMessage.text(folder: "~/app", comments: [c]),
                       "Comments on the changes in ~/app:\n\n1. src/b.ts:4 (+), changed since\n> retry()\nWhy?")
    }

    func testLongQuotesAreCut() throws {
        let d = try diff((1...8).map { "+\($0)" + String(repeating: "x", count: 300) })
        let text = try XCTUnwrap(ReviewMessage.text(folder: "~", comments: [comment(d, 1...8)]))
        let quoted = text.split(separator: "\n").filter { $0.hasPrefix(">") }
        XCTAssertEqual(quoted.count, 7)
        XCTAssertEqual(quoted[0].count, 2 + 200 + 1)
        XCTAssertEqual(quoted[6], "> … 2 more lines")
    }

    func testHiddenCharactersShow() throws {
        let d = try diff(["+a\u{202E}b\u{1B}[0m\tc\u{2028}d\u{200B}\u{E0041}👩\u{200D}💻"])
        let text = try XCTUnwrap(ReviewMessage.text(folder: "~/a\nb", comments: [comment(d, 1...1, "x\u{2066}\ny")]))
        XCTAssertEqual(text, "Comments on the changes in ~/a\u{FFFD}b:\n\n1. src/b.ts:1 (+)\n"
            + "> a\u{FFFD}b\u{FFFD}[0m\tc\u{FFFD}d\u{FFFD}\u{FFFD}👩\u{200D}💻\nx\u{FFFD}\ny")
    }
}
