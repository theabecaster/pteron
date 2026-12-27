import XCTest
@testable import RexKit

/// `git_changes` and `git_diff` as Beacon writes them.
final class GitChangesTests: XCTestCase {
    private func object(_ json: String) throws -> JSONObject { try XCTUnwrap(JSONCodec.decode(json)) }

    private let list = """
    {"root": "/Users/a/app", "branch": "fix", "base": {"name": "main"}, "scope": "uncommitted",
     "comparison": "5f0c", "list": "b1d2",
     "files": [
       {"path": "logo.png", "kind": "modified", "binary": true, "added": null, "removed": null},
       {"path": "run.sh", "kind": "modified", "added": 0, "removed": 0, "old_mode": "100644", "new_mode": "100755"},
       {"path": "src/b.ts", "old_path": "src/a.ts", "kind": "renamed", "added": 1, "removed": 1},
       {"path": "todo.txt", "kind": "staged_only", "added": 1, "removed": 1},
       {"path": "a\u{FFFD}", "path_exact": false, "kind": "new", "added": 2, "removed": 0},
       {"path": "vendor/x", "kind": "repository", "added": null, "removed": null},
       {"path": "z", "kind": "from_the_future", "added": 1, "removed": 0, "more": {}}],
     "total": 9, "added": 4, "removed": 2, "next": 7, "truncated": false, "untracked": true, "submodules": ["sub"]}
    """

    func testAListIsRead() throws {
        let l = try XCTUnwrap(ChangeList(object(list)))
        XCTAssertEqual([l.root, l.branch, l.base, l.comparison, l.list], ["/Users/a/app", "fix", "main", "5f0c", "b1d2"])
        XCTAssertEqual(l.files.map(\.kind), [.modified, .modified, .renamed, .stagedOnly, .new, .repository, .other])
        XCTAssertEqual(l.files.map(\.canOpen), [true, true, true, true, false, false, true])
        XCTAssertTrue(l.files[0].isBinary)
        XCTAssertNil(l.files[0].added)
        XCTAssertEqual([l.files[1].oldMode, l.files[1].newMode, l.files[2].oldPath], ["100644", "100755", "src/a.ts"])
        XCTAssertEqual([l.total, l.added, l.removed, l.next], [9, 4, 2, 7])
        XCTAssertEqual(l.submodules, ["sub"])
    }

    func testAListWithAFileThatCantBeReadIsNoList() throws {
        var o = try object(list)
        o["files"] = [["kind": "new"] as JSONObject]
        XCTAssertNil(ChangeList(o))
        o["files"] = nil
        XCTAssertNil(ChangeList(o))
    }

    func testPagesFollowEachOther() throws {
        var all = try XCTUnwrap(ChangeList(object(list)))
        let ask = try XCTUnwrap(all.nextArguments(session: "session:s", block: "block:b"))
        XCTAssertEqual(JSONCodec.encode(ask),
                       #"{"block":"block:b","list":"b1d2","offset":7,"scope":"uncommitted","session":"session:s"}"#)
        let one = ["path": "zy", "kind": "new"] as JSONObject
        var o = try object(list)
        o["files"] = [one]
        XCTAssertNil(ChangeList(o, offset: 7), "it would ask for the same page forever")
        o["next"] = NSNull()
        XCTAssertNil(ChangeList(o, offset: 7), "eight of nine files are not the list")
        o["files"] = [one, ["path": "zz", "kind": "new"] as JSONObject]
        o["list"] = "other"
        XCTAssertFalse(try all.append(XCTUnwrap(ChangeList(o, offset: 7))))
        o["list"] = "b1d2"
        XCTAssertTrue(try all.append(XCTUnwrap(ChangeList(o, offset: 7))))
        XCTAssertEqual(all.files.count, 9)
        XCTAssertNil(all.nextArguments(session: "session:s", block: "block:b"))
        o["truncated"] = true
        XCTAssertNil(ChangeList(o, offset: 7))
    }

    /// The computer lists the first 1,000 and says how many there are: a list that ends sooner, or
    /// goes on after them, lacks files or never ends.
    func testALongListEndsAtItsThousandthFile() throws {
        var o = try object(list)
        func page(_ files: Int, total: Int, next: Int?, truncated: Bool) {
            o["files"] = (0..<files).map { ["path": "f\($0)", "kind": "new"] as JSONObject }
            (o["total"], o["next"], o["truncated"]) = (total, next as Any? ?? NSNull(), truncated)
        }
        page(2, total: 2000, next: nil, truncated: true)
        XCTAssertNil(ChangeList(o, offset: 7), "nine files are not the first thousand")
        XCTAssertNotNil(ChangeList(o, offset: 998))
        XCTAssertNil(ChangeList(o, offset: 999))
        page(2, total: 2000, next: nil, truncated: false)
        XCTAssertNil(ChangeList(o, offset: 998), "it doesn't say that files are missing")
        page(2, total: 1000, next: nil, truncated: false)
        XCTAssertNotNil(ChangeList(o, offset: 998))
        page(2, total: 2000, next: 1000, truncated: true)
        XCTAssertNil(ChangeList(o, offset: 998), "nothing follows the last one")
        page(2, total: 2000, next: 999, truncated: true)
        XCTAssertNotNil(ChangeList(o, offset: 997))
    }

    func testTwoFilesAreNeverTakenForOne() throws {
        var o = try object(list)
        o["files"] = ["caf\u{e9}.ts", "cafe\u{301}.ts"].map { ["path": $0, "kind": "new"] as JSONObject }
            + [1, 2].map { _ in ["path": "a\u{FFFD}", "path_exact": false, "kind": "new"] as JSONObject }
        (o["next"], o["total"]) = (NSNull(), 4)
        XCTAssertEqual(try Set(XCTUnwrap(ChangeList(o)).files.map(\.id)).count, 4)
    }

    func testAFileIsAskedForAsItWasListed() throws {
        let l = try XCTUnwrap(ChangeList(object(list)))
        XCTAssertEqual(try JSONCodec.encode(XCTUnwrap(FileDiff.arguments(l.files[2], in: l))),
                       #"{"comparison":"5f0c","old_path":"src/a.ts","path":"src/b.ts","root":"/Users/a/app","scope":"uncommitted"}"#)
        XCTAssertNil(try XCTUnwrap(FileDiff.arguments(l.files[0], in: l))["old_path"])
        XCTAssertNil(FileDiff.arguments(l.files[4], in: l))
    }

    func testADiffIsRead() throws {
        let o = try object(#"""
        {"path": "src/b.ts", "old_path": "src/a.ts", "kind": "renamed", "old_mode": "100644", "new_mode": "100644",
         "added": 1, "removed": 1, "binary": false, "large": false, "filter": null,
         "patch": "@@ -1,5 +1,5 @@\n a\n-b\n+B\n c\n d\n e\n", "truncated": false, "inexact": false, "stamp": "9f2c"}
        """#)
        let d = try XCTUnwrap(FileDiff(o))
        XCTAssertEqual(d.diff.lines.count, 7)
        XCTAssertTrue(d.diff.isComplete)
        XCTAssertEqual([d.stamp, d.oldPath, d.filter], ["9f2c", "src/a.ts", nil])
        var unsure = o
        unsure["truncated"] = nil
        XCTAssertEqual(FileDiff(unsure)?.diff.isComplete, false)
        var wrong = o
        wrong["patch"] = "@@ -1,5 +1,5 @@\n a\n"
        XCTAssertNil(FileDiff(wrong))
    }

    func testAFactWithoutTextIsRead() throws {
        let d = try XCTUnwrap(FileDiff(object(#"""
        {"path": "run.sh", "kind": "modified", "old_mode": "100644", "new_mode": "100755", "added": 0, "removed": 0,
         "binary": false, "large": false, "filter": null, "patch": "", "truncated": false, "inexact": false, "stamp": "1"}
        """#)))
        XCTAssertEqual(d.diff, ParsedDiff(lines: []))
        XCTAssertEqual([d.oldMode, d.newMode], ["100644", "100755"])
    }
}
