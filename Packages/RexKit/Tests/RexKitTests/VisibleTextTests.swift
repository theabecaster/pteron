import XCTest
@testable import RexKit

final class VisibleTextTests: XCTestCase {
    func testEachHiddenCharacterShows() {
        let hidden = Array(0x202A...0x202E) + Array(0x2066...0x2069) + Array(0x200B...0x200F) + [0x2028, 0x2029, 0xFEFF, 0x1B, 0x0A, 0xE0041, 0x34F, 0xFE00, 0xFE0F, 0x3164]
        for value in hidden {
            let c = String(Unicode.Scalar(UInt32(value))!)
            XCTAssertEqual(VisibleText.clean("a\(c)b.ts"), "a\u{FFFD}b.ts", String(value, radix: 16))
        }
    }

    func testOrdinaryTextIsLeftAlone() {
        for text in ["src/b.ts", "a\tb", "caf\u{e9} cafe\u{301}", "漢字", "مرحبا", "a\u{FFFD}", ""] {
            XCTAssertTrue(VisibleText.clean(text).unicodeScalars.elementsEqual(text.unicodeScalars), text)
        }
        XCTAssertEqual(VisibleText.clean("a\nb", keepsNewlines: true), "a\nb")
    }

    func testAJoinerStaysOnlyInsideAnEmoji() {
        for emoji in ["👩‍💻", "👩🏽‍💻", "❤️‍🔥", "👨‍👩‍👧", "🤷‍♀️", "1️⃣", "✔︎"] { XCTAssertEqual(VisibleText.clean(emoji), emoji) }
        XCTAssertEqual(VisibleText.clean("a\u{200D}b"), "a\u{FFFD}b")
        XCTAssertEqual(VisibleText.clean("1\u{200D}2"), "1\u{FFFD}2")
        XCTAssertEqual(VisibleText.clean("👩\u{200D}"), "👩\u{FFFD}")
        XCTAssertEqual(VisibleText.clean("\u{200D}👩"), "\u{FFFD}👩")
        XCTAssertEqual(VisibleText.clean("👩\u{200D}\u{200D}💻"), "👩\u{FFFD}\u{FFFD}💻")
    }

    func testAFileIsAskedForByItsExactName() throws {
        let name = "src/a\u{202E}b\u{200B}.ts", old = "src/\u{2066}a.ts"
        let list = try XCTUnwrap(ChangeList([
            "root": "/r\u{200B}", "scope": "branch", "comparison": "c", "list": "l", "total": 1,
            "files": [["path": name, "old_path": old, "kind": "renamed"] as JSONObject],
        ]))
        let args = try XCTUnwrap(FileDiff.arguments(list.files[0], in: list))
        for (key, exact) in [("path", name), ("old_path", old), ("root", "/r\u{200B}")] {
            XCTAssertEqual(args.str(key).map { Array($0.utf8) }, Array(exact.utf8))
        }
    }
}
