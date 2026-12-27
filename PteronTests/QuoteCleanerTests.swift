import Testing
@testable import Pteron

/// What Reply makes of selected text. The marks and frames are as Claude Code 2.1, Codex 0.177
/// and OpenCode 1.18 draw them; the words are made up.
struct QuoteCleanerTests {
    private func clean(_ s: String, from column: Int? = 0) -> String? { QuoteCleaner.clean(s, startColumn: column) }

    // MARK: Agents

    @Test func claudeCode() {
        #expect(clean("⏺ The migration drops a column.\n  Back it up first?") == "The migration drops a column.\nBack it up first?")
        #expect(clean("❯ Rename the button\n  and its test") == "Rename the button\nand its test")
        #expect(clean("❯\u{A0}half typed") == "half typed", "its input box")
        #expect(clean("⏺ Ran the tests\n  ⎿  12 passed\n\n⏺ All good.") == "Ran the tests\n   12 passed\n\nAll good.")
        // From the first word, not from the mark.
        #expect(clean("The migration drops a column.\n  Back it up first?", from: 2) == "The migration drops a column.\nBack it up first?")
    }

    /// `•` is Codex's own mark and what it draws for a list's `-`, in the person's messages too.
    @Test func codex() {
        #expect(clean("• Two things are left:\n\n  • the docs\n  • the tests") == "Two things are left:\n\n• the docs\n• the tests")
        #expect(clean("› • Reply\n  • Share") == "• Reply\n• Share", "the person's list")
        #expect(clean("• the docs\n  • the tests", from: 2) == "• the docs\n• the tests", "from inside a list")
        #expect(clean("• one\n• two") == "• one\n• two")
        #expect(clean("• one", from: nil) == "• one", "a start that isn't known")
    }

    @Test func openCode() {
        #expect(clean("  ┃\n  ┃  Rename the button\n  ┃    and its test\n  ┃\n\n     Done.")
            == "Rename the button\n  and its test\n\nDone.")
        // From inside the first line.
        #expect(clean("Rename the button\n  ┃  and its test\n  ┃  and the docs", from: 5) == "Rename the button\nand its test\nand the docs")
    }

    @Test func aFrameGoesAndItsTextStays() {
        #expect(clean("╭──────────╮\n│ Update   │\n│ is ready │\n╰──────────╯") == "Update\nis ready")
        #expect(clean("Before\n──────────\nAfter") == "Before\n\nAfter")
        #expect(clean("──────\n\n█████░░░") == nil)
        #expect(clean(" \n\t\n") == nil)
    }

    // MARK: What must not change

    @Test func codeListsAndTablesStay() {
        let kept = [
            // A diff.
            "-  let a = 1\n+  let a = 2\n   let b = 3\n@@ -1 +1 @@",
            // A Markdown table and list.
            "| a | b |\n|---|---|\n| 1 | 2 |",
            "- one\n  - two\n* three\n1. four",
            // Shell pipes that go on.
            "cat a.txt \\\n  | sort \\\n  | uniq -c",
            // YAML and Python.
            "jobs:\n  build:\n    steps:\n      - run: make",
            "def f(x):\n    if x:\n        return 1\n    return 2",
            // A table and a tree of box characters.
            "┌───┬───┐\n│ a │ b │\n├───┼───┤\n│ 1 │ 2 │\n└───┴───┘",
            "│ a │ b │\n│ 1 │ 2 │",
            "src\n├── a\n│   └── b\n└── c",
            // A quote of several lines, and marks inside a line.
            "> one\n> two",
            "a • b ❯ c ⏺ d",
            "●no space",
        ]
        for text in kept { #expect(clean(text) == text) }
    }

    /// Only the indent all lines share goes, counted from where the selection began.
    @Test func indentsStayRelative() {
        #expect(clean("    if x:\n        y()\n    z()") == "if x:\n    y()\nz()")
        #expect(clean("if x:\n        y()\n    z()", from: 4) == "if x:\n    y()\nz()")
        #expect(clean("def f(x):\n    return x", from: 0) == "def f(x):\n    return x")
        #expect(clean("def f(x):\n      return x\n      # end", from: 2) == "def f(x):\n    return x\n    # end")
        // From inside the first line's own indent: what is left of it counts.
        #expect(clean("    return x\n  y()", from: 2) == "    return x\ny()")
        #expect(clean("  return x\n    y()\n  z()", from: 2) == "  return x\n  y()\nz()")
        #expect(clean("   return x", from: 2) == "return x")
        #expect(clean("f(x):\n      return x", from: nil) == "f(x):\n    return x", "no more than an agent's own indent")
    }

    @Test func lineEndsAndEmptyLines() {
        #expect(clean("\n\na  \r\n\r\n\r\n\r\nb\u{7}\n\n") == "a\n\nb")
    }
}
