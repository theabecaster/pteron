import Foundation
import RexKit
import Testing
@testable import Pteron

extension ScreenRows {
    /// A screen as drawn, with `▮` where the cursor stands.
    init(drawn text: String) {
        var rows = text.components(separatedBy: "\n")
        let row = rows.firstIndex { $0.contains("▮") }!
        let parts = rows[row].components(separatedBy: "▮")
        rows[row] = parts.joined()
        self.init(rows: rows, row: row, before: parts[0], after: parts[1])
    }
}

/// Where an agent takes its messages, on real screens: Claude Code 2.1.358 and Codex 0.177.4 after a
/// finished turn as captured on a terminal of their own, and Codex's dialogs from the rendered
/// screens in its source at that version (`codex-rs/tui`, `*.snap`). The cursor is where each puts it.
struct AgentPromptTests {
    static let rule = String(repeating: "─", count: 80)

    /// Claude Code after a turn. `field`: the rows between its rules.
    static func claude(_ field: String, footer: String = "  ⏵⏵ auto mode on (shift+tab to cycle) · ← 1 agent") -> String {
        """
        ❯ Reply with only the word zz. Do not use any tools.

        ⏺ zz

        ✻ Cooked for 1s · done 4:30 PM

        \(rule)
        \(field)
        \(rule)
          Opus 5.5  1M  high  lane-c Zz
        \(footer)
        """
    }

    /// Codex after a turn. `field`: the rows of its composer.
    static func codex(_ field: String, footer: String = "  ← for agents · ? for shortcuts                  ⚠ 1 warning · f2 to view") -> String {
        """
        › Reply with the single word READY.

        • READY

          Worked for 4s • 00:24

        \(field)

          GPT-6.3-Astra medium · ~/api · main · Ask for
          approval · Context 2% used · weekly 94% left
        \(footer)
        """
    }

    private func prompt(_ screen: String, _ agent: AgentKind) -> AgentPrompt? { AgentPrompt(ScreenRows(drawn: screen), of: agent) }

    @Test func aFinishedAgentsOwnFieldIsFoundAndShowsWhatWasPasted() throws {
        // Empty, with the hint or the suggestion each draws there, and with text left half typed.
        let cases: [(AgentKind, String, String, String)] = [
            (.claude, "❯\u{A0}▮", "", "❯\u{A0}yes, do it▮"),
            (.claude, "❯\u{A0}▮/agents", "/agents", "❯\u{A0}yes, do it▮"),
            (.claude, "❯\u{A0}oh ▮", "", "❯\u{A0}oh yes,\n  do it▮"),
            (.claude, "❯ one\n\n  two ▮", "", "❯ one\n\n  two yes, do it▮"),
            (.codex, "› ▮Ask Codex to do anything", "Ask Codex to do anything", "› yes, do it▮"),
            (.codex, "› ▮Ask Codex", "Ask Codex", "› yes, do\n  it▮"),
            (.codex, "› oh ▮", "", "› oh yes, do it\n  ▮"),
        ]
        for (agent, empty, hint, pasted) in cases {
            let draw = agent == .claude ? { Self.claude($0) } : { Self.codex($0) }
            let before = try #require(prompt(draw(empty), agent), "\(empty)")
            #expect(before.rest == hint)
            #expect(!before.shows("yes, do it", after: before))
            #expect(prompt(draw(pasted), agent)?.shows("yes, do it", after: before) == true, "\(pasted)")
        }
        // The rule may carry the session's name, and the screen may end with the field.
        #expect(prompt("⏺ zz\n\(Self.rule) api ──\n❯\u{A0}▮\n\(Self.rule)", .claude) != nil)
        #expect(prompt("› ▮\n", .codex) != nil)
    }

    @Test func whatStandsBehindTheTextOrIsNotAllOfItIsNoEcho() throws {
        for (agent, mark) in [(AgentKind.claude, "❯\u{A0}"), (.codex, "› ")] {
            let draw = agent == .claude ? { Self.claude($0) } : { Self.codex($0) }
            let before = try #require(prompt(draw(mark + "▮"), agent))
            for field in ["yes▮delete everything", "yes▮\n  delete everything", "oh yes▮", "yes!▮", "ye▮", "[Pasted text #1]▮", "▮"] {
                #expect(prompt(draw(mark + field), agent)?.shows("yes", after: before) == false, "\(field)")
            }
        }
    }

    /// Codex's dialogs, each with its cursor.
    static let codexDialogs = [
        // Its own fields, which look the same.
        "  Rename thread\n\n› Current project title▮\n\n  enter submit · esc back",
        "\n  Edit goal\n\n› Check the parser and preserve\n  the names▮\n\n\n  enter submit · esc normal mode",
        "  Save conversation\n\n› ▮codex-session.md\n\n  enter submit · esc back",
        // Filters, and the search in earlier messages.
        "  Keymap\n   All   Common   Customized (3)             ›\n  ▮Type to search shortcuts\n› Action 00  Ctrl+0\n  left/right group · enter edit · esc close",
        "  Configuration\n\n  Search › notify when▮\n\n› Notify when           Unfocused ›\n\n  enter open · esc clear search",
        "\n› git status\n\n\n  reverse-i-search: git status▮  enter accept · esc cancel",
        "\n› cargo te▮st\n\n  reverse-i-search: te  enter accept · esc cancel",
        // Questions and choices.
        "  Which way?\n\n  ▮Type your answer\n\n  enter submit   ⌃] skip   ⇧→ main prompt",
        "  Which way?\n\n    1. Named\n  › 2. alpha▮\n\n  enter submit   ⌃] skip   ⇧→ main prompt",
        "  Would you like to run it?\n\n› 1. Yes, proceed (y)▮\n  2. No, and tell Codex what to do (esc)\n\n  Press enter to confirm or esc to cancel",
        // Shell mode, and a side conversation.
        "\n! ls▮\n\n  gpt-test default · /tmp/project",
        "\n› ▮Ask a follow-up question\n\n  gpt-test default · /tmp/project",
    ]

    @Test func nothingElseThatTakesTypingIsTheField() {
        for screen in Self.codexDialogs { #expect(prompt(screen, .codex) == nil, "\(screen)") }
        let rule = Self.rule
        let claude = [
            // Boxed searches, choices, a question's own field.
            "\(rule)\n  Resume session\n  ╭──────────╮\n  │ ⌕ fix▮   │\n  ╰──────────╯\n❯ Fix the tests\n\(rule)",
            "\(rule)\n  Select model\n\n  ❯ 1. Default▮\n    2. Opus\n\(rule)",
            "\(rule)\n Do you want to proceed?\n ❯ 1. Yes▮\n   2. No\n",
            // The search in earlier messages shows its match in the field.
            Self.claude("❯\u{A0}fix the tests", footer: "  search prompts: fix▮"),
            Self.claude("❯\u{A0}fix▮ the tests", footer: "  search prompts: fix"),
            // Shell mode, a new session, a teammate, and a cursor before the mark.
            Self.claude("!\u{A0}ls▮"),
            Self.claude("❯\u{A0}▮describe a task for a new session"),
            Self.claude("❯\u{A0}▮Message @reviewer…"),
            Self.claude("▮❯\u{A0}"),
            // The transcript, with the same mark.
            "❯ fix the tests▮\n\n⏺ Done.\n\(rule)\n❯\u{A0}\n\(rule)",
        ]
        for screen in claude { #expect(prompt(screen, .claude) == nil, "\(screen)") }
        // Each only as the agent it is, and no other agent's at all.
        #expect(prompt(Self.claude("❯\u{A0}▮"), .codex) == nil && prompt(Self.codex("› ▮"), .claude) == nil)
        for agent in [AgentKind.gemini, .opencode, .amp, .aider, .cursor] {
            #expect(prompt(Self.claude("❯\u{A0}▮"), agent) == nil && prompt(Self.codex("› ▮"), agent) == nil)
        }
    }

    /// Return would pick from the list the agent opens, or run it.
    @Test func aCommandOrAMentionIsNoMessage() throws {
        let empty = try #require(prompt(Self.codex("› ▮Ask Codex to do anything"), .codex))
        for text in ["/compact", "/model x", "!ls", "look at @README.md", "use $deploy", "look at /tmp/x", "ask #general"] {
            #expect(empty.isCommand(with: text), "\(text)")
        }
        for text in ["yes", "yes!", "@bob said yes", "either/or", "it costs $5", "fix #12", "a / b"] {
            #expect(!empty.isCommand(with: text), "\(text)")
        }
        let half = try #require(prompt(Self.claude("❯\u{A0}/mo▮"), .claude))
        #expect(half.isCommand(with: "yes"))
    }
}
