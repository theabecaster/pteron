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
        for agent in [AgentKind.gemini, .opencode, .amp, .aider, .cursor, .pi, .qwen] {
            #expect(prompt(Self.claude("❯\u{A0}▮"), agent) == nil && prompt(Self.codex("› ▯Ask Codex"), agent) == nil)
        }
    }

    // MARK: Text that may be cleared

    /// The keys that clear what is typed there, nil when nothing may be.
    private func keys(_ screen: String, _ agent: AgentKind) -> Int? { AgentPrompt.halfTyped(ScreenRows(drawn: screen), of: agent)?.keys.count }

    /// Codex's screen while something is typed, at the width of the captures: status rows, then the hints.
    static func codexDraft(_ field: String = "› draft▮", status: String = "  gpt-5.6 default · /private/tmp/claude-501/\n  work · hi", hints: String = "") -> String {
        "› hi\n\n• READY\n\n  Worked for <1s • 13:19\n\n\n\(field)\n\n\(status)\n\(hints)"
    }

    /// As captured from Claude Code 2.1.358 and Codex 0.177.4, 30 to 120 columns wide.
    @Test func textLeftInTheMainFieldMayBeCleared() {
        #expect(AgentPrompt.halfTyped(ScreenRows(drawn: Self.claude("❯\u{A0}one two▮")), of: .claude)
            == AgentPrompt.HalfTyped(text: "\u{A0}one two", keys: "\u{15}\u{15}"))
        for (field, count) in [("one▮", 2), ("one\n\n  two two\n  three▮", 8), ("one\n  ▮", 4), ("[Pasted text #1 +3 lines]▮", 2),
                               ("one" + String(repeating: "\n  x", count: 15) + "▮", 32)] {
            #expect(keys(Self.claude("❯\u{A0}" + field), .claude) == count, "\(field)")
            #expect(keys(Self.codexDraft("› " + field), .codex) == count, "\(field)")
        }
        for footer in ["  ⏸ manual mode on", "  ⏸ plan mode on (shift+tab to cycle)", "  ⏵⏵ accept edits on", "  ⏵⏵ bypass permissions on",
                       "  -- INSERT -- ⏵⏵ auto mode on (shift+tab to cycle)",
                       "  ⏵⏵ bypass permissions on (shift+tab to cycle) · ↓ to manage\n\n  ⏺ main\n  ◯ general-purpose  wait a bit      8s"] {
            #expect(keys(Self.claude("❯\u{A0}draft▮", footer: footer), .claude) == 2, "\(footer)")
        }
        let named = "─── api work ─\n❯\u{A0}draft▮\n──────────────\n  ⏵⏵ auto mode on\n\n  ⏺ main\n  ◯ general-purpose"
        #expect(keys(named, .claude) == 2)
        for hints in ["", "  ⌃/ for side", "      ⚠ 1 warning · f2 to view", "  ctrl+/ for side      ⚠ 2 warnings · f2 to view", "  ⌃/ for side   ⚠ 1 · f2"] {
            #expect(keys(Self.codexDraft(hints: hints), .codex) == 2, "\(hints)")
        }
        #expect(keys(Self.codexDraft(status: "  gpt-5.6 default · ~/work · hi · Main\n  [default]"), .codex) == 2)
    }

    // MARK: Where what is typed may be guessed

    @Test func theMainFieldIsFoundWithItsFirstCharacter() {
        func field(_ screen: String, _ agent: AgentKind) -> EchoField? { AgentPrompt.mainField(ScreenRows(drawn: screen), of: agent) }
        #expect(field(Self.claude("❯\u{A0}▮"), .claude) == EchoField(markRow: 7))
        #expect(field(Self.claude("❯\u{A0}▯try \"fix the tests\""), .claude) == EchoField(markRow: 7, hinted: true))
        #expect(field(Self.claude("❯\u{A0}/help▮"), .claude) == EchoField(markRow: 7, first: 0x2f))
        #expect(field(Self.claude("❯\u{A0}one\n  two▮"), .claude) == EchoField(markRow: 7, first: 0x6f))
        #expect(field(Self.codexDraft(), .codex) == EchoField(markRow: 7, first: 0x64))
        #expect(field(Self.codex("› ▯Ask Codex to do anything"), .codex)?.hinted == true)
        // Text behind the cursor, another conversation's field, another agent.
        #expect(field(Self.claude("❯\u{A0}hello ther▮e"), .claude) == nil)
        #expect(field(Self.claude("❯\u{A0}note▮", footer: "  ⏵⏵ bypass permissions on\n\n  ◯ main\n  ⏺ general-purpose"), .claude) == nil)
        #expect(field(Self.codexDraft(hints: "  Side from main thread · ⌃/ to switch · ⌃c to archive"), .codex) == nil)
        #expect(field(Self.claude("❯\u{A0}▮"), .pi) == nil)
    }

    /// As captured from Claude Code 2.1.358 and Codex 0.177.4 with vim's keys on, 30 to 100 columns wide.
    /// Claude Code says INSERT and nothing in NORMAL, where the first key may be a command: the predictor
    /// sees the change. Codex says both, and gets no guess in either.
    @Test func anEmptyFieldIsAskedForItsFooterToo() {
        func field(_ screen: String, _ agent: AgentKind) -> EchoField? { AgentPrompt.mainField(ScreenRows(drawn: screen), of: agent) }
        func claude(_ footer: String, field: String = "❯\u{A0}▮") -> String { Self.claude(field, footer: footer) }
        for (footer, inserts) in [
            ("  -- INSERT -- ⏵⏵ auto mode on (shift+tab to cycle) · ← for agents      Not logged in · run /login\n    ◐ medium · /effort", true),
            ("  -- INSERT -- ⏵⏵ auto mode on · ← for agents\n                    Not logged in · run /login", true),
            ("  ⏵⏵ auto mode on (shift+tab to cycle) · ← fo…\n                    Not logged in · run /login", false),
            ("  ⏵⏵ auto mode on · ← for a…\n  Not logged in · run /login", false),
            ("  ⏸ manual mode on · ? for shortcuts · ← for agents", false),
            (" -- INSERT -- ⏵⏵ auto mode on", true),
        ] {
            #expect(field(claude(footer), .claude) == EchoField(markRow: 7, inserts: inserts), "\(footer)")
            #expect(field(claude(footer, field: "❯\u{A0}hello▮"), .claude)?.inserts == inserts, "\(footer)")
        }
        // Its other fields, with nothing typed in them and no hint.
        for footer in ["", "  -- INSERT -- ⏵⏵ auto mode\n  Not logged in · run /login", "  ⏵⏵ auto mode · enter to create · esc twice to clear · ctrl+f to find",
                       "  ⏵⏵ bypass permissions on (shift+tab to cycle) · esc to stop\n\n  ◯ main\n  ⏺ general-purpose"] {
            #expect(field(claude(footer), .claude) == nil, "\(footer)")
        }
        #expect(field("\(Self.rule) wait a bit ─\n❯\u{A0}▮\n\(Self.rule)\n  ⏵⏵ auto mode on (shift+tab to cycle)", .claude) == nil)

        let empty = "› ▯Ask Codex to do anything"
        for hints in ["  ← for agents · ? for shortcuts                                           ⚠ 1 warning · f2 to view",
                      "  ← for agents         ⚠ 1 warning · f2 to view", "  ← for agents   ⚠ 1 · f2", "  ? for shortcuts", "",
                      "  ← for agents · esc to interrupt                                         ⚠ 2 warnings · f2 to view"] {
            #expect(field(Self.codexDraft(empty, hints: hints), .codex) == EchoField(markRow: 7, hinted: true), "\(hints)")
        }
        // Text typed while it works, which a reply doesn't clear.
        for hints in ["  tab to queue message", "  tab to queue message · esc to interrupt"] {
            #expect(field(Self.codexDraft(hints: hints), .codex) == EchoField(markRow: 7, first: 0x64), "\(hints)")
            #expect(keys(Self.codexDraft(hints: hints), .codex) == nil, "\(hints)")
        }
        for mode in ["NORMAL", "INSERT"] {
            for hints in ["  ← for agents · ? for shortcuts                                  \(mode) · ⚠ 1 warning · f2 to view",
                          "  ← for agents                \(mode) · ⚠ 1 · f2", "  ← for agents   \(mode) · ⚠ 1", "   \(mode)"] {
                #expect(field(Self.codexDraft(empty, hints: hints), .codex) == nil, "\(hints)")
            }
        }
        #expect(field(Self.codexDraft(empty, hints: "  Side from main thread · ⌃/ to switch · ⌃c to archive"), .codex) == nil)
        #expect(field(Self.codexDraft(empty, status: "  gpt-5.6 default · ~/work · Agent"), .codex) == nil)
        #expect(field("\(empty)\n\n  enter submit · esc back\n", .codex) == nil)
    }

    /// Which rows below the field say that it is the main one, against the rule written as regular expressions,
    /// which cost too much for a key.
    @Test func aRowBelowTheFieldIsReadToTheLetter() {
        let nb = "\u{A0}"
        func expect(_ row: String, _ accepted: Bool, _ rule: Bool, _ found: [Bool], _ note: String) {
            #expect(rule == accepted, "the rule: \(note) \(row.debugDescription)")
            for f in found { #expect(f == accepted, "\(note) \(row.debugDescription)") }
        }
        func claude(_ row: String, _ accepted: Bool) {
            let rule = row.trimmingCharacters(in: .whitespaces).prefixMatch(of: /(-- INSERT -- )?(⏵⏵|⏸) [a-z ]+ on( |$)/) != nil
            expect(row, accepted, rule, ["▮", "draft▮"].map { AgentPrompt.mainField(ScreenRows(drawn: Self.claude("❯\u{A0}\($0)", footer: row)), of: .claude) != nil }
                   + [keys(Self.claude("❯\u{A0}draft▮", footer: row), .claude) != nil], "claude")
        }
        for row in ["  ⏵⏵ auto mode on", "  ⏸ plan mode on (shift+tab to cycle)", "  -- INSERT -- ⏵⏵ auto mode on", "  -- INSERT -- ⏸ manual mode on · x",
                    "  ⏵⏵ bypass  permissions on", "  ⏵⏵  auto mode on", "  ⏵⏵   on", "  ⏵⏵ on on", "  ⏵⏵ on on x", "  ⏵⏵ a on off", "  ⏵⏵ a on (on"] { claude(row, true) }
        for row in ["  --  INSERT -- ⏵⏵ auto mode on", "  -- INSERT --  ⏵⏵ auto mode on", "  -- INSERT  -- ⏵⏵ auto mode on", "  -- INSERT --⏵⏵ auto mode on",
                    "  --\(nb)INSERT -- ⏵⏵ auto mode on", "  -- INSERT --\(nb)⏵⏵ auto mode on", "  -- INSERT -- -- INSERT -- ⏵⏵ auto mode on", "  -- NORMAL -- ⏵⏵ auto mode on",
                    "  INSERT ⏵⏵ auto mode on", "  ⏵⏵\(nb)auto mode on", "  ⏵⏵ auto\(nb)mode on", "  ⏵⏵ auto mode\(nb)on", "  ⏵⏵ auto mode on\(nb)x", "  ⏵⏵ on", "  ⏵⏵  on", "  ⏵⏵ on x",
                    "  ⏵⏵auto mode on", "  ⏵ auto mode on", "  ⏵⏵⏵ auto mode on", "  ⏵⏵ Auto mode on", "  ⏵⏵ auto-mode on", "  ⏵⏵ autó mode on", "  ⏵⏵ auto mode 2 on", "  ⏵⏵ auto mode on·",
                    "  ⏵⏵ auto mode only", "  ⏵⏵ auto mode (on on", "  ⏵⏵ auto mode", "  x ⏵⏵ auto mode on"] { claude(row, false) }

        func codex(_ hints: String, reply: Bool, guess: Bool) {
            var row = hints.trimmingCharacters(in: .whitespaces)
            let quiet = /(\S+ for side)?\s*(⚠ \d+( warnings?)?( · \S+( to view)?)?)?/
            expect(hints, reply, row.wholeMatch(of: quiet) != nil, [keys(Self.codexDraft(hints: hints), .codex) != nil], "codex, a reply")
            row.trimPrefix(/(← for agents|tab to queue message)?( · )?(\? for shortcuts|esc to interrupt)?/)
            expect(hints, guess, row.wholeMatch(of: quiet) != nil,
                   ["› draft▮", "› ▯Ask Codex to do anything"].map { AgentPrompt.mainField(ScreenRows(drawn: Self.codexDraft($0, hints: hints)), of: .codex) != nil }, "codex, a guess")
        }
        for hints in ["", "  ⌃/ for side", "  ctrl+s for side   ⚠ 2 warnings · /status to view", "  ⌃/ for side⚠ 1", "  ⌃/ for side\(nb)⚠ 1", "  ⚠ 1", "  ⚠ 12 warning", "  ⚠ 1 · f2",
                      "  ⚠ 1 warnings · f2", "  ⚠ 1 warning · f2 to view", "  ⚠ ٣ warnings", "  ⚠ ½", "  ⚠ 3\u{20E3}", "  ⚠ for side"] { codex(hints, reply: true, guess: true) }
        for hints in ["  ? for shortcuts", "  ← for agents · ? for shortcuts   ⚠ 1", "  tab to queue message · esc to interrupt", "  ← for agents⌃/ for side", "  · ? for shortcuts",
                      "  ← for agents\(nb)⚠ 1"] { codex(hints, reply: false, guess: hints != "  · ? for shortcuts") }
        for hints in ["  NORMAL\(nb)⌃/ for side", "  NORMAL ⌃/ for side", "  ⌃/\(nb)for side", "  ⌃/  for side", "  ⌃/ for  side", "  ⌃/ for sides", "  ⌃/ for side x", "  for side", "  ⌃/ for side ⌃/ for side",
                      "  ⚠", "  ⚠1", "  ⚠  1", "  ⚠\(nb)1", "  ⚠ x", "  ⚠ 1x", "  ⚠ 1  warning", "  ⚠ 1 warningss", "  ⚠ 1 warning ·", "  ⚠ 1 ·  f2", "  ⚠ 1\(nb)· f2", "  ⚠ 1 · f2\(nb)x",
                      "  ⚠ 1 · f2 to  view", "  ⚠ 1 · f2 to view x", "  ⚠ 1 · a b", "  ⚠ 1 warning · NORMAL\(nb)f2 to view", "  NORMAL · ⚠ 1"] { codex(hints, reply: false, guess: false) }
    }

    /// After the keys the field may hold less than before, and never more or something else.
    @Test func whatIsLeftOfTheTextIsToldFromNewText() {
        func half(_ field: String) -> AgentPrompt.HalfTyped? { AgentPrompt.halfTyped(ScreenRows(drawn: Self.claude("❯\u{A0}" + field)), of: .claude) }
        for (before, after, less) in [
            ("one\n  two▮", "one\n  two▮", true), ("one\n  two▮", "one\n  ▮", true), ("one\n  two▮", "one ▮", true), ("one\n  two▮", "one tw▮", true),
            ("on▮", "one▮", false), ("one▮", "two▮", false), ("one▮", "one ▮", false), ("one▮", "one\n  ▮", false), ("one two▮", "two▮", false),
        ] {
            #expect(half(before)?.shrinks(to: half(after)!) == less, "\(before) \(after)")
        }
    }

    @Test func nothingElseIsCleared() {
        // Another destination, or one that can't be told from it.
        let rule = String(repeating: "─", count: 40)
        let claude = [
            "\(rule) wait a bit ─\n❯\u{A0}note▮\n\(rule)\n  ⏵⏵ bypass permissions on (shift+tab to cycle) · esc to stop\n\n  ◯ main\n  ⏺ general-purpose",
            "\(rule) wait a bit ─\n❯\u{A0}note▮\n\(rule)\n  ⏵⏵ bypass permissions on\n\n  ◯ main",
            "\(rule) api work ─\n❯\u{A0}draft▮\n\(rule)\n  ⏵⏵ auto mode on (shift+tab to cycle)",
            Self.claude("❯\u{A0}some text▮", footer: "  ⏵⏵ auto mode · enter to create · esc twice to clear · ctrl+f to find"),
            Self.claude("❯\u{A0}some text▮", footer: "  ⏵⏵ auto mode · enter to c…"),
            Self.claude("❯\u{A0}note▮", footer: "  ⏵⏵ bypass permissions on\n\n  ◯ main\n  ⏺ general-purpose"),
            // Layouts that say nothing.
            Self.claude("❯\u{A0}draft▮", footer: ""), Self.claude("❯\u{A0}draft▮", footer: "  ? for shortcuts"),
            Self.claude("❯\u{A0}fix▮", footer: "  search prompts: fix"), Self.claude("!\u{A0}ls▮"),
            // More than is on the screen, or than one write clears; the cursor not at the end.
            "─── ↑ 30 more \(rule)\n  line 30\n  line 31▮\n\(rule)\n  ⏵⏵ auto mode on",
            Self.claude("❯\u{A0}one" + String(repeating: "\n  x", count: 16) + "▮"),
            Self.claude("❯\u{A0}hello ther▮e"), Self.claude("❯\u{A0}one▮\n  two"), Self.claude("❯\u{A0}▮draft"),
            // Nothing typed.
            Self.claude("❯\u{A0}▮"), Self.claude("❯\u{A0}▯/agents"),
        ]
        for screen in claude { #expect(keys(screen, .claude) == nil, "\(screen)") }
        let status = "  gpt-5.6 default · /private/tmp/claude-501/\n  work"
        let codex = [
            // A side conversation, with its name in the last row and in a pane too narrow for that.
            Self.codexDraft(status: status + " · Agent", hints: "  Side from main thread · ⌃/ to switch · ⌃c to archive"),
            Self.codexDraft(hints: "  Side from main thread · ⌃/ to switch · ⌃c to archive"),
            Self.codexDraft(status: status + " · Agent"), Self.codexDraft(status: status + " ·\n  Agent"),
            Self.codexDraft(status: status + " · Robie [explorer]"), Self.codexDraft(status: "  gpt-5.6 default · ~/very/lo…"),
            // Beside the main one.
            "                  │› child text▮\n›                 │\n                  │  gpt-5.6 · Agent\n  gpt-5.6 · hi    │\n                  │",
            "› parent▮         │\n                  │  gpt-5.6\n  gpt-5.6 · hi    │\n                  │",
            "› parent          │\n                  │› child text▮\n                  │\n  gpt-5.6 · hi    │  gpt-5.6\n                  │",
            Self.codexDraft(hints: "  Dot · ⌃/ to switch"), Self.codexDraft(hints: "   NORMAL"), Self.codexDraft(hints: "   Shell mode"),
            Self.codexDraft(hints: "  Copied"), Self.codexDraft("! ls▮", hints: "   Shell mode"),
            // No status line, more text above, the cursor not at the end, a further paragraph below.
            "› draft▮\n\n", Self.codexDraft("› line 42      ↑\n  line 43▮"), Self.codexDraft("› dra▮ft"), Self.codexDraft("› one▮\n  two"),
            Self.codexDraft("› one▮\n\n  two"), Self.codexDraft("› one" + String(repeating: "\n  x", count: 16) + "▮"),
            Self.codexDraft("› ▯Ask Codex to do anything"), Self.codexDraft("› ▮"),
        ] + Self.codexDialogs + Self.codexDialogs.map { $0 + "\n" }
        for screen in codex { #expect(keys(screen, .codex) == nil, "\(screen)") }
        for agent in [AgentKind.gemini, .opencode, .amp, .aider, .cursor, .pi, .qwen] {
            #expect(keys(Self.claude("❯\u{A0}draft▮"), agent) == nil && keys(Self.codexDraft(), agent) == nil)
        }
        #expect(keys(Self.claude("❯\u{A0}draft▮"), .codex) == nil && keys(Self.codexDraft(), .claude) == nil)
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
