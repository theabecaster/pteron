import XCTest
@testable import RexKit

final class DiffParserTests: XCTestCase {
    func testLinesTakeTheNumbersOfTheirSide() throws {
        let d = try XCTUnwrap(DiffParser.parse("@@ -10,3 +20,4 @@ func a()\n one\n-two\n+TWO\n+2.5\n three\n@@ -40 +51 @@\n-x\n+y\n"))
        XCTAssertEqual(d.lines, [
            DiffLine(kind: .hunk, text: "@@ -10,3 +20,4 @@ func a()"),
            DiffLine(kind: .context, old: 10, new: 20, text: "one"),
            DiffLine(kind: .removed, old: 11, text: "two"),
            DiffLine(kind: .added, new: 21, text: "TWO"),
            DiffLine(kind: .added, new: 22, text: "2.5"),
            DiffLine(kind: .context, old: 12, new: 23, text: "three"),
            DiffLine(kind: .hunk, text: "@@ -40 +51 @@"),
            DiffLine(kind: .removed, old: 40, text: "x"),
            DiffLine(kind: .added, new: 51, text: "y"),
        ])
        XCTAssertTrue(d.isComplete)
    }

    func testSourceThatLooksLikeAHeaderIsSource() throws {
        let d = try XCTUnwrap(DiffParser.parse("@@ -1,2 +1,2 @@\n--- a/x\n-@@ -1 +1 @@\n+++ b/x\n+@@ -9,9 +9,9 @@\n"))
        XCTAssertEqual(d.lines.map(\.kind), [.hunk, .removed, .removed, .added, .added])
        XCTAssertEqual(d.lines.dropFirst().map(\.text), ["-- a/x", "@@ -1 +1 @@", "++ b/x", "@@ -9,9 +9,9 @@"])
    }

    func testLineEndingsAndAMissingNewline() throws {
        let d = try XCTUnwrap(DiffParser.parse("@@ -1,2 +1,2 @@\n a\r\n-b\r\n\\ No newline at end of file\n+b\n\\ No newline at end of file\n"))
        XCTAssertEqual(d.lines.map(\.kind), [.hunk, .context, .removed, .noNewline, .added, .noNewline])
        XCTAssertEqual(d.lines.map(\.text)[1...2], ["a", "b"])
        XCTAssertEqual(d.lines.map(\.hasReturn), [false, true, true, false, false, false])
    }

    func testAPatchThatDoesNotAddUpIsRefused() {
        XCTAssertNil(DiffParser.parse("hello\n"))
        XCTAssertNil(DiffParser.parse("@@ -1,2 +1,2 @@\n a\n"), "a line is missing")
        XCTAssertNil(DiffParser.parse("@@ -1 +1 @@\n a\n+b\n"), "a line too many")
        XCTAssertNil(DiffParser.parse("@@ -1 +1 @@\n?a\n"))
        XCTAssertNil(DiffParser.parse("@@ -99999999999999999999 +1 @@\n a\n"))
        XCTAssertNil(DiffParser.parse("@@ -0,0 +0,0 @@\n"))
        XCTAssertEqual(DiffParser.parse("")?.lines, [])
    }

    func testOfACutPatchOnlyWholeLinesTakeComments() throws {
        let torn = try XCTUnwrap(DiffParser.parse("@@ -1,3 +1,3 @@\n a\n-b\n+hal", truncated: true))
        XCTAssertFalse(torn.isComplete)
        XCTAssertEqual(torn.lines.map(\.canComment), [false, true, true, false])
        let whole = try XCTUnwrap(DiffParser.parse("@@ -1,3 +1,3 @@\n a\n-b\n", truncated: true))
        XCTAssertEqual(whole.lines.map(\.canComment), [false, true, true])
        XCTAssertEqual(DiffParser.parse("@@ -1 +1 @@\n a\n@@ -9", truncated: true)?.lines.count, 2)
    }

    func testInexactAndCutLinesTakeNoComment() throws {
        let long = String(repeating: "x", count: DiffLine.longest)
        let d = try XCTUnwrap(DiffParser.parse("@@ -0,0 +1,4 @@\n+a\u{FFFD}\n+\(long)\n+\(long)y\n+né\t\n"))
        XCTAssertEqual(d.lines.map(\.canComment), [false, false, true, false, true])
        XCTAssertEqual(d.lines.map(\.isPlain), [true, false, true, true, false])
    }

    func testASelectionStaysInItsHunkAndOnLinesThatTakeComments() throws {
        let d = try XCTUnwrap(DiffParser.parse(
            "@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+c\n\\ No newline at end of file\n@@ -9,2 +9,2 @@\n d\n-\u{FFFD}\n+e\n"))
        XCTAssertEqual(d.rows(from: 1, to: 99), 1...4, "the note between two lines is passed, not ended on")
        XCTAssertEqual(d.rows(from: 2, to: 3), 2...2)
        XCTAssertEqual(d.rows(from: 4, to: -5), 1...4)
        XCTAssertEqual(d.rows(from: 7, to: 9), 7...7, "an inexact line stops it")
        XCTAssertNil(d.rows(from: 0, to: 2))
        XCTAssertNil(d.rows(from: 50, to: 2))
    }
}
