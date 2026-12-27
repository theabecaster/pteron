import Foundation
import Testing
@testable import Pteron

/// What an item adds to a draft: only ever a suffix, after a blank line.
struct DraftInsertTests {
    @Test func aQuoteLeavesTheCursorOnALineOfItsOwn() {
        #expect(DraftInsert.suffix(for: [.quote("a\n\nb")], after: "") == "> a\n>\n> b\n\n")
    }

    @Test func whatIsThereGetsOneBlankLineAfterIt() {
        for (existing, gap) in [("", ""), ("x", "\n\n"), ("x\n", "\n"), ("x\n\n", ""), ("x\n\n\n", "")] {
            #expect(DraftInsert.suffix(for: [.quote("q")], after: existing) == gap + "> q\n\n")
            #expect(DraftInsert.suffix(for: [.text("t")], after: existing) == gap + "t", "text gets no line end")
        }
    }

    @Test func severalPiecesKeepTheirOrder() {
        let pieces: [DraftPiece] = [.quote("q1"), .text("t1"), .quote("q2"), .text(""), .text("t2")]
        #expect(DraftInsert.suffix(for: pieces, after: "x") == "\n\n> q1\n\nt1\n\n> q2\n\nt2")
        #expect(DraftInsert.suffix(for: [.text("")], after: "x").isEmpty)
        let file = StagedFile(url: URL(fileURLWithPath: "/a/b"), name: "b", size: 1)
        #expect(DraftInsert.suffix(for: [.file(file)], after: "x").isEmpty, "a file never touches the text")
    }
}
