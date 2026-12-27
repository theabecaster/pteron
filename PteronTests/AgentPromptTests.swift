import Foundation
import RexKit
import Testing
@testable import Pteron

extension ScreenRows {
    /// A screen as drawn, with `▮` where the cursor stands, or `▯` before a hint, which is drawn faint.
    init(drawn screen: String) {
        let text = screen.replacingOccurrences(of: "▯", with: "▮")
        var rows = text.components(separatedBy: "\n")
        let row = rows.firstIndex { $0.contains("▮") }!
        let parts = rows[row].components(separatedBy: "▮")
        rows[row] = parts.joined()
        self.init(rows: rows, row: row, before: parts[0], after: parts[1], hint: screen.contains("▯"))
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

    /// What a reply needs before it is pasted.
    private func takesReply(_ screen: String, _ agent: AgentKind) -> Bool { prompt(screen, agent)?.isEmpty == true }

    @Test func aFinishedAgentsOwnEmptyFieldTakesAReplyAndShowsIt() {
        // Empty, with the hint or the suggestion each draws there, and the reply, wrapped or not.
        let cases: [(AgentKind, String, [String])] = [
            (.claude, "❯\u{A0}▮", ["❯\u{A0}1. yes, do it▮", "❯\u{A0}1. yes,\n  do it▮"]),
            (.claude, "❯\u{A0}▯/agents", ["❯\u{A0}1. yes, do it▮"]),
            (.codex, "› ▯Ask Codex to do anything", ["› 1. yes, do it▮", "› 1. yes, do\n  it▮", "› 1. yes, do it\n  ▮"]),
            // A narrow pane, with enough of the hint left.
            (.codex, "› ▯Ask Codex", ["› 1.\n  yes,\n  do it▮"]),
        ]
        for (agent, empty, pasted) in cases {
            let draw = agent == .claude ? { Self.claude($0) } : { Self.codex($0) }
            #expect(takesReply(draw(empty), agent), "\(empty)")
            #expect(prompt(draw(empty), agent)?.holds("1. yes, do it") == false, "\(empty)")
            for field in pasted {
                #expect(prompt(draw(field), agent)?.holds("1. yes, do it") == true, "\(field)")
                #expect(!takesReply(draw(field), agent), "\(field)")
            }
        }
        // The rule may carry the session's name, and the screen may end with the field.
        #expect(takesReply("⏺ zz\n\(Self.rule) api ──\n❯\u{A0}▮\n\(Self.rule)", .claude))
        #expect(takesReply("› ▯Ask Codex to do anything\n", .codex))
    }

    @Test func aHalfWrittenMessageTakesNoReply() {
        for field in ["oh ▮", "oh▮", "▮delete everything", "▮d", "one\n\n  two ▮", "one ▮\n  two", "▮\n  two", "\n  ▮"] {
            #expect(!takesReply(Self.claude("❯\u{A0}" + field), .claude), "\(field)")
            #expect(!takesReply(Self.codex("› " + field), .codex), "\(field)")
        }
        // The hint's own words, typed.
        #expect(!takesReply(Self.codex("› ▮Ask Codex to do anything"), .codex))
    }

    /// Only the hint tells the main field from one whose text goes to somebody else.
    @Test func anotherDestinationTakesNoReplyAlsoWhereItsHintIsCut() {
        for hint in ["describe a task for a new session", "describe a t", "de", "Message @reviewer…", "Message @", "Mess"] {
            #expect(!takesReply(Self.claude("❯\u{A0}▯\(hint)"), .claude), "\(hint)")
        }
        for hint in ["Ask a follow-up question", "Ask a", "Ask ", "Ask"] {
            #expect(!takesReply(Self.codex("› ▯\(hint)"), .codex), "\(hint)")
        }
        #expect(!takesReply(Self.codex("› ▮"), .codex), "no hint at all")
        // Somebody writes there already.
        #expect(!takesReply(Self.codex("› Please ▮"), .codex) && !takesReply(Self.claude("❯\u{A0}Please ▮"), .claude))
    }

    @Test func whatIsNotExactlyTheReplyIsNoEcho() {
        for (agent, mark) in [(AgentKind.claude, "❯\u{A0}"), (.codex, "› ")] {
            let draw = agent == .claude ? { Self.claude($0) } : { Self.codex($0) }
            #expect(prompt(draw(mark + "yes▮"), agent)?.holds("yes") == true)
            for field in ["yes▮delete everything", "yes▮\n  delete everything", "oh yes▮", "yes!▮", "ye▮", "[Pasted text #1]▮", "▮"] {
                #expect(prompt(draw(mark + field), agent)?.holds("yes") != true, "\(field)")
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
        "\n› ▯Ask a follow-up question\n\n  gpt-test default · /tmp/project",
    ]

    @Test func nothingElseThatTakesTypingIsTheField() {
        for screen in Self.codexDialogs { #expect(!takesReply(screen, .codex), "\(screen)") }
        let rule = Self.rule
        let claude = [
            // Boxed searches, choices, a question's own field.
            "\(rule)\n  Resume session\n  ╭──────────╮\n  │ ⌕ fix▮   │\n  ╰──────────╯\n❯ Fix the tests\n\(rule)",
            "\(rule)\n  Select model\n\n  ❯ 1. Default▮\n    2. Opus\n\(rule)",
            "\(rule)\n Do you want to proceed?\n ❯ 1. Yes▮\n   2. No\n",
            // The search in earlier messages shows its match in the field.
            Self.claude("❯\u{A0}fix the tests", footer: "  search prompts: fix▮"),
            Self.claude("❯\u{A0}fix▮ the tests", footer: "  search prompts: fix"),
            // Shell mode, and a cursor before the mark.
            Self.claude("!\u{A0}ls▮"),
            Self.claude("▮❯\u{A0}"),
            // The transcript, with the same mark.
            "❯ fix the tests▮\n\n⏺ Done.\n\(rule)\n❯\u{A0}\n\(rule)",
        ]
        for screen in claude { #expect(!takesReply(screen, .claude), "\(screen)") }
        // Each only as the agent it is, and no other agent's at all.
        #expect(prompt(Self.claude("❯\u{A0}▮"), .codex) == nil && prompt(Self.codex("› ▯Ask Codex"), .claude) == nil)
        for agent in [AgentKind.gemini, .opencode, .amp, .aider, .cursor] {
            #expect(prompt(Self.claude("❯\u{A0}▮"), agent) == nil && prompt(Self.codex("› ▯Ask Codex"), agent) == nil)
        }
    }

    /// A dialog that opened after the paste went holds the text, and Return is held back.
    @Test func aDialogThatHoldsTheReplyIsNoEcho() {
        #expect(prompt("  Rename thread\n\n› yes▮\n\n  enter submit · esc back", .codex) == nil)
        #expect(prompt("\n› yes\n\n  reverse-i-search: yes▮  enter accept · esc cancel", .codex)?.holds("yes") != true)
        #expect(prompt(Self.claude("❯\u{A0}yes▮", footer: "  search prompts: yes"), .claude) == nil)
    }

    /// Return would pick from the list the agent opens, or run it.
    @Test func aCommandOrAMentionIsNoMessage() {
        for text in ["/compact", "/model x", "!ls", "look at @README.md", "use $deploy", "look at /tmp/x", "ask #general"] {
            #expect(ReplyText.isCommand(text), "\(text)")
        }
        for text in ["yes", "yes!", "@bob said yes", "either/or", "it costs $5", "fix #12", "a / b"] {
            #expect(!ReplyText.isCommand(text), "\(text)")
        }
    }
}
