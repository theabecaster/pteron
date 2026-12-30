import Foundation
import GlanceModel
@testable import RexKit
import Testing
import UserNotifications
@testable import Pteron

/// A reply from a finished agent's notification: it reaches the very agent whose result the
/// notification showed, once, and otherwise nothing is typed and the text is a draft.
@MainActor
@Suite struct NotificationReplyTests {
    typealias Rig = NotificationActionsTests.Rig
    typealias FakeChannel = GlanceActionsTests.FakeChannel

    static let at = "2026-12-27T10:00:00.123456Z"
    static let record: JSONObject = ["app": "claude", "state": "done", "msg": "All tests pass.", "updated_at": at,
                                     "owner": ["pid": 71, "name": "claude"] as JSONObject]
    static let claude: JSONObject = ["pid": 71, "name": "claude"]
    static let zsh: JSONObject = ["pid": 70, "name": "zsh"]
    static let words = "now fix the docs"
    static let info: [String: String] = [
        "server": NotificationActionsTests.address, "session_id": "session:1", "window_id": "window:1", "block_id": "block:1a",
        "fp": ActionGuard.fingerprint(state: "done", kind: nil, message: "All tests pass."), "at": at,
    ]
    static let key = TerminalHostPool.Key(server: UUID(uuidString: NotificationActionsTests.serverID)!, session: "session:1", block: "block:1a")
    static func word(_ text: String = "now fix the docs") -> String {
        let tap = PushAction.actionID(request: "1a-done", delivered: NotificationActionsTests.delivered, action: "REPLY")
        return "reply-\(ReplySender.id(tap: tap, text: text).uuidString)"
    }
    static let typed = "\u{1b}[200~now fix the docs\u{1b}[201~"

    /// `field`: what Claude Code's own shows, up to the cursor (`▮`).
    static func look(_ field: String = "❯\u{A0}▮", record: JSONObject = Self.record, front: JSONObject = Self.claude,
                     paste: Bool? = true) -> PaneLook {
        look(screen: AgentPromptTests.claude(field), record: record, front: front, paste: paste)
    }

    static func look(screen: String, record: JSONObject = Self.record, front: JSONObject = Self.claude,
                     paste: Bool? = true) -> PaneLook {
        PaneLook(statuses: ["": ProgramStatus(record)], front: PaneLook.Program(["foreground": front]), takesPaste: paste,
                 screen: ScreenRows(drawn: screen))
    }

    static func with(_ changes: JSONObject) -> JSONObject { record.merging(changes) { $1 } }

    static func reply(_ text: String = "now fix the docs", delivered: Date = NotificationActionsTests.delivered) -> PushActionResponse {
        PushActionResponse(action: PushAction.reply, request: "1a-done", delivered: delivered, title: "Claude · api", subtitle: "work",
                           thread: NotificationActionsTests.address, info: info, text: text)
    }

    /// A pane that shows the text once it was pasted.
    static func channel(_ looks: [PaneLook?] = [Self.look(), Self.look("❯\u{A0}now fix the\n  docs▮")]) -> FakeChannel {
        let c = FakeChannel()
        c.looks = looks
        return c
    }

    private func draft(_ rig: Rig) -> String { rig.compose.slots.slot(for: Self.key).text }

    // MARK: Sent

    @Test func aReplyIsPastedThenEnteredAndTheNotificationGoes() async {
        let rig = Rig(channel: Self.channel())
        await rig.handle(Self.reply())
        #expect(rig.channel?.written == [Self.typed, "\r"])
        #expect(rig.channel?.calls == ["look", "write", "look", "write", "close"])
        // Only the reply's own: by now the push's identifier may name the agent's next question.
        #expect(rig.seen.removed == [[Self.word()]] && rig.seen.replaced.isEmpty && rig.seen.handled == 1)
        #expect(draft(rig).isEmpty)
        #expect(rig.seen.answered == [ResultRef(record: "", at: Self.at)])
        // The same response again types nothing and changes nothing.
        await rig.handle(Self.reply())
        #expect(rig.channel?.written.count == 2 && rig.seen.replaced.isEmpty && rig.seen.handled == 2)
    }

    @Test func theAgentMayBeAScriptAndDrawLate() async {
        let node: JSONObject = ["pid": 71, "name": "node", "script": "/x/codex.js"]
        let record = Self.with(["app": "codex", "owner": ["pid": 71, "name": "node"] as JSONObject])
        func look(_ field: String) -> PaneLook { Self.look(screen: AgentPromptTests.codex(field), record: record, front: node) }
        let empty = look("› ▯Ask Codex to do anything")
        let rig = Rig(channel: Self.channel([empty, empty, look("› now fix the docs▮")]))
        await rig.handle(Self.reply())
        #expect(rig.channel?.written == [Self.typed, "\r"])
    }

    /// Claude Code's own installer on Linux: Rex names the program by its version there.
    @Test func theAgentMayBeNamedByItsVersion() async {
        let front = AgentDetectTests.claudeLinuxBare.merging(["pid": 71]) { $1 }
        let record = Self.with(["app": "claude-code", "owner": ["pid": 71, "name": "2.1.329"] as JSONObject])
        let rig = Rig(channel: Self.channel([Self.look(record: record, front: front), Self.look("❯\u{A0}now fix the docs▮", record: record, front: front)]))
        await rig.handle(Self.reply())
        #expect(rig.channel?.written == [Self.typed, "\r"])
        #expect(ProcessNames.versioned("/opt/tool/versions/1.2/bin") == nil && ProcessNames.versioned("/x/claude/versions/next") == nil)
        #expect(ProcessNames.versioned("/x/node/versions/24.1") == "node")
    }

    // MARK: Not sent

    @Test func whatIsNotThatAgentWithThatResultGetsNothingAndTheTextIsADraft() async {
        let ssh: JSONObject = ["pid": 80, "name": "ssh"], vim: JSONObject = ["pid": 81, "name": "vim"]
        let moved = "Not sent: the agent has moved on. Your reply is a draft in its pane: “now fix the docs”"
        let unsure = "Not sent: couldn't check that the agent is still there. Your reply is a draft in its pane: “now fix the docs”"
        let nowhere = "Not sent: couldn't find where this agent takes a message. Your reply is a draft in its pane: “now fix the docs”"
        let written = "Not sent: something else is already typed in the pane. Your reply is a draft in its pane: “now fix the docs”"
        let gemini = Self.with(["app": "gemini", "owner": ["pid": 71, "name": "gemini"] as JSONObject])
        var textless = Self.look()
        textless.screen = nil
        var programless = Self.look()
        programless.front = nil
        let cases: [(String, PaneLook?, String)] = [
            ("the same words in a later report", Self.look(record: Self.with(["updated_at": "2026-12-27T10:05:00Z"])), moved),
            ("other words", Self.look(record: Self.with(["msg": "Done."])), moved),
            ("a failure with the same words", Self.look(record: Self.with(["state": "error"])), moved),
            ("a question", Self.look(record: Self.with(["state": "blocked"])), moved),
            ("it works", Self.look(record: Self.with(["state": "working"])), moved),
            ("a shell in front", Self.look(front: Self.zsh), moved),
            ("ssh in front", Self.look(front: ssh), moved),
            ("an editor the agent started", Self.look(front: vim), moved),
            ("another agent it started", Self.look(front: ["pid": 72, "name": "codex"]), moved),
            ("one of its own kind it started", Self.look(front: ["pid": 72, "name": "claude"]), moved),
            ("another agent's report from behind it", Self.look(record: Self.with(["app": "codex"])), moved),
            ("the same agent started again", Self.look(front: ["pid": 99, "name": "claude"]), moved),
            ("the old id, another agent", Self.look(front: ["pid": 71, "name": "codex"]), moved),
            ("no bracketed paste", Self.look(paste: false), moved),
            ("modes not told", Self.look(paste: nil), unsure),
            ("no owner told", Self.look(record: Self.with(["owner": NSNull()])), unsure),
            ("no processes told", programless, unsure),
            ("no text told", textless, unsure),
            ("a filter", Self.look(screen: "╭───╮\n│ ⌕ ▮ │\n╰───╯\n❯ Fix the tests"), nowhere),
            ("a half-written message with the cursor inside", Self.look("❯\u{A0}plea▮se"), written),
            ("a half-written message to who knows whom", Self.look(screen: AgentPromptTests.claude("❯\u{A0}please▮", footer: "")), written),
            ("typed on this phone, still on its way", PaneLook(statuses: [:], inputWaits: true), written),
            ("a side conversation", Self.look(screen: AgentPromptTests.codex("› ▯Ask a follow-up question"),
                                              record: Self.with(["app": "codex", "owner": ["pid": 71, "name": "codex"] as JSONObject]),
                                              front: ["pid": 71, "name": "codex"]), nowhere),
            ("an agent whose field isn't known", Self.look(record: gemini, front: ["pid": 71, "name": "gemini"]), nowhere),
            ("no answer", nil, "Not sent: the computer couldn't be reached. Your reply is a draft in its pane: “now fix the docs”"),
            ("no record", PaneLook(statuses: [:]), "Not sent: the agent is gone. Your reply: “now fix the docs”"),
        ]
        for (name, look, words) in cases {
            let rig = Rig(channel: Self.channel([look]))
            await rig.handle(Self.reply())
            #expect(rig.channel?.written.isEmpty == true, "\(name)")
            #expect(draft(rig) == "now fix the docs", "\(name)")
            #expect(rig.seen.replaced.map(\.body) == [words], "\(name)")
            #expect(rig.seen.removed.isEmpty && rig.seen.handled == 1, "\(name)")
        }
    }

    // MARK: Text left half typed in the field

    static let half = "❯\u{A0}half\n  typed▮", clear = "\u{15}\u{15}\u{15}\u{15}"
    static let shown = "❯\u{A0}now fix the docs▮"
    static let clearedWords = "Not sent: the text typed in the pane was cleared, but the reply couldn't follow. Your reply is saved in Compose: “now fix the docs”"
    static let maybeClearedWords = "Not sent: the text typed in the pane may have been cleared. Check the pane. Your reply is saved in Compose: “now fix the docs”"

    @Test func textLeftHalfTypedIsClearedAndOnlyTheReplyIsSent() async {
        // Drawn late, too: it goes only once the field is seen to be empty.
        for late in [[], [Self.look(Self.half)], [Self.look(Self.half), Self.look("❯\u{A0}ha▮")]] {
            let rig = Rig(channel: Self.channel([Self.look(Self.half), Self.look(Self.half)] + late + [Self.look(), Self.look(Self.shown)]))
            await rig.handle(Self.reply())
            #expect(rig.channel?.written == [Self.clear, Self.typed, "\r"])
            #expect(rig.channel?.calls == ["look", "look", "write"] + late.map { _ in "look" } + ["look", "write", "look", "write", "close"])
            #expect(draft(rig).isEmpty && rig.seen.replaced.isEmpty && rig.seen.answered.count == 1)
        }
        let record = Self.with(["app": "codex", "owner": ["pid": 71, "name": "codex"] as JSONObject])
        func look(_ field: String) -> PaneLook {
            Self.look(screen: AgentPromptTests.codexDraft(field), record: record, front: ["pid": 71, "name": "codex"])
        }
        // A blank line in it, which the check for an empty field doesn't take for the field.
        let half = look("› one\n\n  two▮")
        let codex = Rig(channel: Self.channel([half, half, look("› ▯Ask Codex to do anything"), look("› now fix the docs▮")]))
        await codex.handle(Self.reply())
        #expect(codex.channel?.written == [Self.clear + "\u{15}\u{15}", Self.typed, "\r"])
        let side = Rig(channel: Self.channel([half, half, look("› ▯Ask a follow-up question")]))
        await side.handle(Self.reply())
        #expect(side.channel?.written == [Self.clear + "\u{15}\u{15}"], "the hint tells after all that it is another field")
    }

    /// Nothing at all is typed, not even the keys that clear.
    @Test func aFieldThatChangesBeforeTheClearIsLeftAlone() async {
        let half = Self.look(Self.half)
        let moved = "Not sent: the agent has moved on.", written = "Not sent: something else is already typed in the pane."
        let cases: [(String, PaneLook?, String)] = [
            ("typed on", Self.look("❯\u{A0}half\n  typed o▮"), written), ("deleted", Self.look("❯\u{A0}half▮"), written),
            ("the cursor moved", Self.look("❯\u{A0}half\n  type▮d"), written), ("sent, and empty again", Self.look(), written),
            ("a menu", Self.look(screen: "╭───╮\n│ ⌕ ▮ │\n╰───╯"), written),
            ("it works on it", Self.look(Self.half, record: Self.with(["state": "working"])), moved),
            ("a later report", Self.look(Self.half, record: Self.with(["updated_at": "2"])), moved),
            ("no owner told", Self.look(Self.half, record: Self.with(["owner": NSNull()])), moved),
            ("another owner", Self.look(Self.half, record: Self.with(["owner": ["pid": 99, "name": "claude"] as JSONObject])), moved),
            ("another agent's report", Self.look(Self.half, record: Self.with(["app": "codex"])), moved),
            ("a shell", Self.look(Self.half, front: Self.zsh), moved), ("no answer", nil, "Not sent: the computer couldn't be reached."),
        ]
        for (name, second, words) in cases {
            let rig = Rig(channel: Self.channel([half, second]))
            await rig.handle(Self.reply())
            #expect(rig.channel?.written == [] && draft(rig) == Self.words, "\(name)")
            #expect(rig.seen.replaced.first?.body.hasPrefix(words) == true, "\(name)")
        }
        let command = Rig(channel: Self.channel([half]))
        await command.handle(Self.reply("/clear"))
        #expect(command.channel?.written == [] && command.channel?.calls == ["look", "close"])
        // Too little time left for the reply to follow.
        let slow = Rig(channel: Self.channel([half, half, Self.look(), Self.look(Self.shown)]))
        slow.channel?.afterLook = { slow.clock.advance(11) }
        await slow.handle(Self.reply())
        #expect(slow.channel?.written == [] && slow.seen.replaced.first?.body.hasPrefix(written) == true)
        // The same, once the second look ended, and once the keys waited to leave.
        for waits in [false, true] {
            let late = Rig(channel: Self.channel([half, half, Self.look(), Self.look(Self.shown)]))
            late.channel?.afterLook = { if !waits, late.channel?.calls == ["look", "look"] { late.clock.advance(11) } }
            late.channel?.beforeWrite = { if waits { late.clock.advance(11) } }
            await late.handle(Self.reply())
            #expect(late.channel?.calls == ["look", "look", "close"], "\(waits)")
            #expect(late.seen.replaced.first?.body.hasPrefix(written) == true && draft(late) == Self.words, "\(waits)")
        }
        let locked = Rig(channel: Self.channel([half]))
        var on = false
        locked.typing.refuses = { on }
        locked.channel?.beforeWrite = { on = true }
        await locked.handle(Self.reply())
        #expect(locked.channel?.written == [] && locked.seen.replaced.map(\.body) == [NotificationCopy.actionLocked])
    }

    /// The field is cleared once at most, and the reply goes only into the empty one.
    @Test func afterTheClearTheReplyFollowsIntoAnEmptyFieldOrNotAtAll() async {
        let half = Self.look(Self.half)
        var textless = Self.look()
        textless.screen = nil
        // What the looks after the clear find, and how many there are.
        let cases: [(String, [PaneLook?], Int)] = [
            ("empties too late", Array(repeating: half, count: 8), 8),
            ("typed on", [Self.look("❯\u{A0}half\n  typed on▮")], 1), ("a space", [Self.look("❯\u{A0}half\n  typed ▮")], 1),
            ("something new", [Self.look("❯\u{A0}new▮")], 1), ("new, with the cursor inside", [Self.look("❯\u{A0}ne▮w")], 1),
            ("grows back", [Self.look("❯\u{A0}ha▮"), Self.look("❯\u{A0}half▮")], 2),
            ("no answer", [nil], 1), ("no text told", [textless], 1),
            ("it works", [Self.look(record: Self.with(["state": "working"]))], 1), ("a shell", [Self.look(front: Self.zsh)], 1),
            ("no owner told", [Self.look(record: Self.with(["owner": NSNull()]))], 1),
            ("another field", [Self.look("❯\u{A0}▯Message @reviewer…")], 1), ("a menu", [Self.look(screen: "╭───╮\n│ ⌕ ▮ │\n╰───╯")], 1),
        ]
        for (name, after, looks) in cases {
            // The field empties right after, and would show the reply: only the look before that stops it.
            let rig = Rig(channel: Self.channel([half, half] + after + [Self.look(), Self.look(Self.shown)]))
            await rig.handle(Self.reply())
            #expect(rig.channel?.written == [Self.clear], "\(name)")
            #expect(rig.channel?.calls.filter { $0 == "look" }.count == 2 + looks, "\(name)")
            #expect(rig.seen.replaced.map(\.body) == [Self.maybeClearedWords] && rig.seen.replaced.first?.category == "AGENT_REPLY_KEPT", "\(name)")
            // No word of the reply left: a draft like any other.
            #expect(draft(rig) == Self.words && rig.compose.slots.slot(for: Self.key).draft.maybeTyped == nil, "\(name)")
        }
        for (deliveries, written, words) in [
            ([.unknown], [Self.clear], Self.maybeClearedWords), ([.partial], [Self.clear], Self.maybeClearedWords),
            ([.delivered, .unsent], [Self.clear, Self.typed], Self.clearedWords),
            ([.delivered, .refused], [Self.clear, Self.typed], Self.clearedWords),
            ([.delivered, .unknown], [Self.clear, Self.typed], NotificationCopy.replyUnknown(Self.words)),
        ] as [([TerminalStream.Delivery], [String], String)] {
            let rig = Rig(channel: Self.channel([half, half, Self.look(), Self.look(Self.shown)]))
            rig.channel?.deliveries = deliveries
            await rig.handle(Self.reply())
            #expect(rig.channel?.written == written && rig.seen.replaced.map(\.body) == [words], "\(deliveries)")
        }
        // Typed at the computer right behind the clear: Return is held back.
        let joined = Rig(channel: Self.channel([half, half, Self.look(), Self.look("❯\u{A0}xnow fix the docs▮")]))
        await joined.handle(Self.reply())
        #expect(joined.channel?.written == [Self.clear, Self.typed])
    }

    @Test func whenTheTimeRunsOutAfterTheClearThePersonIsToldOfIt() async {
        let rig = Rig(channel: Self.channel([Self.look(Self.half), Self.look(Self.half), Self.look()]))
        rig.channel?.afterWrite = { rig.seen.expire?() }
        let seen = Rig(channel: Self.channel([Self.look(Self.half), Self.look(Self.half), Self.look()]))
        // The field was seen to be empty, and the reply is about to leave.
        seen.channel?.beforeWrite = { if seen.channel?.written.count == 1 { seen.seen.expire?() } }
        for (rig, words) in [(rig, Self.maybeClearedWords), (seen, Self.clearedWords)] {
            await rig.handle(Self.reply())
            #expect(rig.seen.posted.map(\.body) == [words])
            await eventually { !draft(rig).isEmpty }
            #expect(rig.channel?.written == [Self.clear] && draft(rig) == Self.words)
        }
    }

    @Test func aCommandIsNotTyped() async {
        let rig = Rig(channel: Self.channel())
        await rig.handle(Self.reply("/clear"))
        #expect(rig.channel?.written.isEmpty == true && draft(rig) == "/clear")
        #expect(rig.seen.replaced.first?.body.hasPrefix("Not sent: the agent would take it as a command or a mention.") == true)
    }

    @Test func theWordAboutAReplyIsQuietAndOpensThePane() async throws {
        let rig = Rig(channel: Self.channel([nil]))
        await rig.handle(Self.reply())
        let word = try #require(rig.seen.replaced.first), content = word.content
        // Of its own: the agent's next result, under the push's identifier, doesn't replace it.
        #expect(word.identifier == Self.word() && content.title == "Claude · api")
        #expect(content.categoryIdentifier == "AGENT_REPLY_KEPT" && content.interruptionLevel == .active && content.sound == nil)
        #expect(PushRoute(userInfo: content.userInfo)?.blockID == "block:1a")
        // It was due by itself too, had the app ended first.
        #expect(rig.seen.scheduled.map(\.identifier) == [Self.word()] && rig.seen.log.contains("schedule 60"))
        #expect(PushAction.replyID(Self.word()) == rig.compose.slots.slot(for: Self.key).draft.id, "it names its draft")
    }

    @Test func aDraftThatIsThereStaysAndTheReplyWaitsBehindIt() async {
        let rig = Rig(channel: Self.channel([nil]))
        let slot = rig.compose.slots.slot(for: Self.key)
        slot.text = "half written"
        await rig.handle(Self.reply())
        #expect(slot.text == "half written" && slot.unsent.map(\.text) == ["now fix the docs"])
    }

    @Test func withoutAPaneToKeepItInTheNotificationHoldsTheText() async {
        let rig = Rig(channel: Self.channel(), servers: [])
        await rig.handle(Self.reply())
        #expect(rig.channel?.calls.isEmpty == true && rig.compose.slots.count == 0)
        #expect(rig.seen.replaced.map(\.body) == ["Not sent. Your reply: “now fix the docs”"])
        #expect(rig.seen.replaced.first?.category == "NOTICE", "never tidied away")
    }

    @Test func anEmptyReplyAndOneTooLongTypeNothing() async {
        let empty = Rig(channel: Self.channel())
        await empty.handle(Self.reply(" \n\t"))
        #expect(empty.channel?.calls.isEmpty == true && empty.seen.replaced.map(\.body) == ["Not sent: the reply was empty."])
        let long = Rig(channel: Self.channel()), text = String(repeating: "a", count: ReplyText.limit + 1)
        await long.handle(Self.reply(text))
        #expect(long.channel?.calls.isEmpty == true && draft(long) == text)
    }

    // MARK: Between the text and its Return

    @Test func returnIsHeldBackWhenAnythingChangedAfterTheText() async {
        let shown = "❯\u{A0}now fix the docs▮"
        let cases: [(String, PaneLook?)] = [
            ("the agent ended", Self.look(shown, front: Self.zsh)),
            ("another agent", Self.look(shown, front: ["pid": 99, "name": "claude"])),
            ("a question came", Self.look(shown, record: Self.with(["state": "blocked"]))),
            ("a later report", Self.look(shown, record: Self.with(["updated_at": "2"]))),
            ("no owner told", Self.look(shown, record: Self.with(["owner": NSNull()]))),
            ("the paste mode went off", Self.look(shown, paste: false)),
            ("no answer", nil),
            ("the agent started another", Self.look(shown, front: ["pid": 72, "name": "codex"])),
            ("a menu that ignores it", Self.look()),
            ("a menu that took it as its filter", Self.look(screen: "╭───╮\n│ ⌕ now fix the docs▮ │\n╰───╯\n❯ Fix the docs")),
            ("the same words elsewhere", Self.look(screen: "⏺ now fix the docs\n" + AgentPromptTests.claude("❯\u{A0}▮"))),
            ("a mark in place of the text", Self.look("❯\u{A0}[Pasted text #1]▮")),
            ("typed on at the desk", Self.look("❯\u{A0}now fix the docs, and▮")),
            ("text behind the cursor", Self.look("❯\u{A0}now fix the docs▮delete everything")),
            ("the screen not told", { var l = Self.look(); l.screen = nil; return l }()),
        ]
        for (name, after) in cases {
            let rig = Rig(channel: Self.channel([Self.look(), after]))
            await rig.handle(Self.reply())
            #expect(rig.channel?.written == [Self.typed], "\(name)")
            // Whether it is there can't be seen: a copy stays, which nothing sends by itself.
            #expect(draft(rig) == Self.words && rig.seen.replaced.map(\.body) == [NotificationCopy.replyTyped(Self.words)], "\(name)")
            #expect(rig.compose.slots.slot(for: Self.key).draft.maybeTyped == true, "\(name)")
        }
    }

    @Test func anUncertainWriteIsNeverTriedAgain() async {
        let paste = Rig(channel: Self.channel())
        paste.channel?.deliveries = [.unknown]
        await paste.handle(Self.reply())
        #expect(paste.channel?.written == [Self.typed])
        let enter = Rig(channel: Self.channel())
        enter.channel?.deliveries = [.delivered, .unknown]
        await enter.handle(Self.reply())
        #expect(enter.channel?.written == [Self.typed, "\r"])
        for rig in [paste, enter] {
            #expect(rig.seen.replaced.map(\.body) == [NotificationCopy.replyUnknown(Self.words)] && draft(rig) == Self.words)
            #expect(rig.seen.replaced.first?.category == "NOTICE" && rig.seen.removed.isEmpty)
            // Another reply to the same result right after is held back, and kept.
            await rig.handle(Self.reply("again"))
            #expect(rig.compose.slots.slot(for: Self.key).unsent.map(\.text) == ["again"] && rig.channel?.written.contains { $0.contains("again") } == false)
        }
    }

    @Test func aWriteThatNeverLeftOrWasRefusedGivesTheTextBack() async {
        for delivery in [TerminalStream.Delivery.unsent, .refused] {
            let rig = Rig(channel: Self.channel())
            rig.channel?.deliveries = [delivery]
            await rig.handle(Self.reply())
            #expect(rig.channel?.written == [Self.typed] && draft(rig) == "now fix the docs")
            #expect(rig.compose.slots.slot(for: Self.key).draft.maybeTyped == nil, "a draft like any other")
        }
    }

    @Test func aComputerThatNeverAnswersEndsAsADraft() async {
        let rig = Rig(channel: Self.channel())
        rig.channel?.silent = ["look"]
        await rig.handle(Self.reply())
        #expect(rig.channel?.written.isEmpty == true && draft(rig) == "now fix the docs")
        #expect(rig.seen.replaced.first?.body.hasPrefix("Not sent: the computer couldn't be reached.") == true)
    }

    // MARK: iOS ends the time

    @Test func whenTheTimeRunsOutBeforeTheTextLeftItNeverLeaves() async {
        let rig = Rig(channel: Self.channel())
        rig.channel?.beforeWrite = { rig.seen.expire?() }
        await rig.handle(Self.reply())
        #expect(rig.channel?.written.isEmpty == true && rig.seen.handled == 1 && rig.seen.replaced.isEmpty)
        #expect(rig.seen.posted.map(\.category) == ["AGENT_REPLY_KEPT"])
        await eventually { !draft(rig).isEmpty }
        #expect(draft(rig) == "now fix the docs")
    }

    @Test func whenTheTimeRunsOutAfterTheTextLeftReturnNeverLeaves() async {
        let rig = Rig(channel: Self.channel())
        rig.channel?.beforeWrite = { if rig.channel?.written.count == 1 { rig.seen.expire?() } }
        await rig.handle(Self.reply())
        #expect(rig.channel?.written == [Self.typed])
        #expect(rig.seen.posted.map(\.body) == [NotificationCopy.replyUnknown(Self.words)])
        await eventually { !draft(rig).isEmpty }
        #expect(draft(rig) == Self.words)
    }

    /// The person was told that it may not have been sent, and that a copy is there. So it is.
    @Test func whenTheTimeRunsOutAfterReturnTheCopyStays() async {
        let rig = Rig(channel: Self.channel())
        rig.channel?.afterWrite = { if rig.channel?.written.count == 2 { rig.seen.expire?() } }
        await rig.handle(Self.reply())
        #expect(rig.seen.posted.map(\.body) == [NotificationCopy.replyUnknown(Self.words)] && rig.seen.removed.isEmpty)
        await eventually { !draft(rig).isEmpty }
        #expect(draft(rig) == Self.words)
    }

    // MARK: Before anything else

    @Test func theNoticeIsDueBeforeTheAppsModelIsThere() async {
        let held = NotificationActionsTests.HeldLimits()
        let rig = Rig(channel: Self.channel(), attached: false, held: held)
        let run = Task { await rig.handle(Self.reply()) }
        await eventually { !rig.seen.scheduled.isEmpty }
        // A launch that ends here still tells the person, with their words.
        #expect(rig.seen.log == ["begin", "schedule 60"])
        #expect(rig.seen.scheduled.first?.body.contains(Self.words) == true && rig.seen.scheduled.first?.category == "NOTICE")
        rig.attach()
        await run.value
        #expect(rig.channel?.written == [Self.typed, "\r"] && rig.seen.removed == [[Self.word()]])
        await held.release()
    }

    @Test func withoutThatNoticeNothingIsTyped() async {
        let rig = Rig(channel: Self.channel())
        rig.seen.takesScheduled = false
        await rig.handle(Self.reply())
        #expect(rig.channel?.written.isEmpty == true && draft(rig) == Self.words)
    }

    // MARK: On disk

    /// iOS ends the app at each step, and it starts again: the same tap types nothing more, another
    /// reply to that result is held back, and the text is there unless it is known to be sent.
    @Test func afterEachStepAnotherLaunchTypesNothingAndLosesNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("replies-\(UUID().uuidString)")
        var copies: [URL] = []
        defer { for c in copies + [folder] { try? FileManager.default.removeItem(at: c) } }
        func end() {
            copies.append(folder.appendingPathExtension("\(copies.count)"))
            try? FileManager.default.copyItem(at: folder, to: copies[copies.count - 1])
        }
        let rig = Rig(channel: Self.channel(), compose: ComposeIntake(store: DraftStore(folder: folder)))
        // After the mark, after the paste, after Return, after the last save.
        rig.channel?.beforeWrite = { if copies.isEmpty { end() } }
        rig.channel?.afterWrite = { end() }
        await rig.handle(Self.reply())
        end()
        #expect(copies.count == 4 && rig.channel?.written == [Self.typed, "\r"])

        for (n, copy) in copies.enumerated() {
            let sent = n == 3
            let next = Rig(channel: Self.channel(), compose: ComposeIntake(store: DraftStore(folder: copy)))
            next.clock.advance(5)
            await next.handle(Self.reply())
            #expect(next.channel?.calls.isEmpty == true && draft(next) == (sent ? "" : Self.words), "\(n)")
            #expect(next.compose.slots.slot(for: Self.key).draft.maybeTyped == (sent ? nil : true), "Compose says so, \(n)")
            #expect(next.seen.replaced.map(\.body) == (sent ? [] : [NotificationCopy.replyUnknown(Self.words)]), "\(n)")
            // The word that is due goes with a reply that was sent, and only that.
            #expect(next.seen.removed == (sent ? [[Self.word()]] : []), "\(n)")

            await next.handle(Self.reply("no, the tests"))
            let slot = next.compose.slots.slot(for: Self.key)
            #expect(next.channel?.calls.isEmpty == true, "\(n)")
            #expect(([slot.draft] + slot.unsent).map(\.text) == (sent ? [] : [Self.words]) + ["no, the tests"], "\(n)")

            // Much later the same result may be answered again.
            next.clock.advance(ComposeIntake.replyHold)
            next.channel?.looks = [Self.look(), Self.look("❯\u{A0}then the tests▮")]
            await next.handle(Self.reply("then the tests"))
            #expect(next.channel?.written.count == 2, "\(n)")
        }
    }

    /// A reply that never left holds nothing back, also not after a relaunch.
    @Test func aReplyThatWasNotTypedHoldsNoOtherBack() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("replies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = Rig(channel: Self.channel([nil]), compose: ComposeIntake(store: DraftStore(folder: folder)))
        await first.handle(Self.reply("first"))
        let next = Rig(channel: Self.channel(), compose: ComposeIntake(store: DraftStore(folder: folder)))
        await next.handle(Self.reply())
        #expect(next.channel?.written == [Self.typed, "\r"] && draft(next) == "first")
    }

    /// The disk fills up between two replies: the second isn't typed, and what was there stays.
    @Test func aFullDiskTypesNothingAndDeletesNoOtherDraft() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("replies-\(UUID().uuidString)")
        let disk = FileManager.default
        let compose = ComposeIntake(store: DraftStore(folder: folder), retries: [], say: { _ in })
        let rig = Rig(channel: Self.channel(), compose: compose)
        compose.load()
        await compose.flush()
        compose.slots.slot(for: .init(server: Self.key.server, session: "session:1", block: "block:other")).text = "half written"
        #expect(await compose.flush())
        try disk.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer {
            try? disk.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? disk.removeItem(at: folder)
        }
        await rig.handle(Self.reply())
        #expect(rig.channel?.calls.isEmpty == true)
        #expect(rig.seen.replaced.map(\.body) == ["Not sent. Your reply: “now fix the docs”"])
        #expect(try String(contentsOf: folder.appendingPathComponent("drafts.json"), encoding: .utf8).contains("half written"))
    }

    /// The notification about a kept reply goes with that very draft: opened, or emptied, whatever
    /// else is written there.
    @Test func aKeptRepliesNotificationFollowsItsOwnDraft() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("replies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let rig = Rig(channel: Self.channel([nil]), compose: ComposeIntake(store: DraftStore(folder: folder)))
        await rig.handle(Self.reply())
        let slot = rig.compose.slots.slot(for: Self.key), id = try #require(PushAction.replyID(Self.word()))
        var told = 0
        rig.compose.draftsChanged = { told += 1 }
        #expect(rig.compose.unopened(server: Self.key.server) == [id])
        // For the next visit, as a share leaves it: nobody has seen it yet.
        slot.open = true
        #expect(rig.compose.unopened(server: Self.key.server) == [id] && told == 0)
        slot.onScreen = true
        #expect(rig.compose.unopened(server: Self.key.server) == [] && told == 1)
        slot.open = false

        await rig.handle(Self.reply("another"))
        slot.text = ""
        slot.takeUnsent()
        let other = slot.draft.id
        #expect(slot.draft.maybeTyped == nil)
        #expect(slot.text == "another" && rig.compose.unopened(server: Self.key.server) == [other])
        slot.text = ""
        slot.text = "mine"
        await rig.compose.flush()
        #expect(rig.compose.unopened(server: Self.key.server)?.contains(other) == false && told >= 2)
    }

    @Test func nothingIsTypedThatCouldNotBeSaved() async throws {
        // A file where the folder should be: every write fails.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("replies-\(UUID().uuidString)")
        let rig = Rig(channel: Self.channel(), compose: ComposeIntake(store: DraftStore(folder: folder), retries: [], say: { _ in }))
        rig.compose.load()
        await rig.compose.flush()
        try Data().write(to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        await rig.handle(Self.reply())
        #expect(rig.channel?.calls.isEmpty == true)
        #expect(rig.seen.replaced.map(\.body) == ["Not sent. Your reply: “now fix the docs”"])
    }

    // MARK: The pure parts

    @Test func theTextIsOneLineWithoutControlCharacters() {
        #expect(ReplyText.clean(" a\r\nb\tc\u{1b}[201~\u{9b}\u{3} 👩‍💻\n") == "a b c[201~ 👩‍💻")
        #expect(ReplyText.clean("\u{0}\n") == "")
    }

    /// What an uncertain reply says in Compose goes with its text.
    @Test func theLineInComposeGoesWithTheReply() {
        let slot = ComposeSlot()
        slot.replyEnded(ComposeDraft(text: "yes", maybeTyped: true), .unsure)
        slot.text = "yes, please"
        #expect(slot.draft.maybeTyped == true)
        #expect(!slot.sendEnded(slot.startSend(), .delivered) && slot.draft.maybeTyped == nil)
        slot.replyEnded(ComposeDraft(text: "yes", maybeTyped: true), .unsure)
        slot.text = ""
        slot.text = "another"
        #expect(slot.draft.maybeTyped == nil)
    }

    // MARK: Beside the other features

    /// Require Face ID on: a reply types nothing, and its words are in the draft and nowhere else.
    @Test func withRequireFaceIDOnAReplyIsADraftAndNothingQuotesIt() async throws {
        let rig = Rig(channel: Self.channel(), locked: true)
        await rig.handle(Self.reply())
        #expect(rig.channel?.calls.isEmpty == true && draft(rig) == Self.words)
        let told = try #require(rig.seen.replaced.first)
        #expect(told.category == PushAction.replyKept && PushRoute(userInfo: told.content.userInfo)?.blockID == "block:1a")
        for r in rig.seen.scheduled + rig.seen.replaced {
            #expect(NotificationTidy.namesNothing(title: r.title, subtitle: r.subtitle, body: r.body))
            #expect(!r.info.values.contains { $0.contains(Self.words) } && r.info["fp"] == nil)
        }
        #expect(rig.seen.scheduled.count == 1 && rig.seen.replaced.count == 1)
    }

    /// Turned on while the pane is read, and between the text and its Return.
    @Test func theSettingIsAskedBeforeEachWrite() async {
        let rig = Rig(channel: Self.channel()), late = Rig(channel: Self.channel())
        var on = false
        rig.typing.refuses = { on }
        rig.channel?.beforeWrite = { on = true }
        await rig.handle(Self.reply())
        #expect(rig.channel?.written.isEmpty == true && draft(rig) == Self.words && rig.seen.replaced.map(\.body) == [NotificationCopy.actionLocked])
        var after = false
        late.typing.refuses = { after }
        late.channel?.afterWrite = { after = true }
        await late.handle(Self.reply())
        #expect(late.channel?.written == [Self.typed] && draft(late) == Self.words)
    }

    /// A reply that comes back is for the agent it was written to, as comments on changes are.
    @Test func aReplyThatComesBackIsForItsAgentWhereThatIsKnown() async {
        let known = Rig(channel: Self.channel([Self.look("❯\u{A0}please ▮")]))
        await known.handle(Self.reply())
        #expect(known.compose.slots.slot(for: Self.key).draft.recipient == FrontProgram(pid: 71, name: "claude"))
        let unknown = Rig(channel: Self.channel([nil]))
        await unknown.handle(Self.reply())
        #expect(draft(unknown) == Self.words && unknown.compose.slots.slot(for: Self.key).draft.recipient == nil)
    }

    /// The session closed before the person saw the reply: it isn't dropped until one notice with
    /// Copy has told of it, in the open app.
    @Test func aReplyWhosePaneIsGoneIsToldOfOnceBeforeItGoes() async {
        let rig = Rig(channel: Self.channel(), locked: true)
        var front = false, held: (@MainActor () -> Void)?, told: [(text: String, action: Notice.Action)] = []
        rig.compose.inFront = { front }
        rig.compose.whenOpen = { held = $0 }
        rig.compose.tell = { told.append(($0, $1)) }
        await rig.handle(Self.reply())
        rig.compose.load()
        rig.compose.places = { ([Self.key.server], { _ in .init(sessions: ["session:2"], whole: true) { _ in nil } }) }
        rig.compose.prune()
        held?()
        #expect(told.isEmpty && draft(rig) == Self.words, "the app isn't in front")
        front = true
        rig.compose.prune()
        #expect(told.isEmpty && draft(rig) == Self.words, "under the cover")
        held?()
        #expect(told.map(\.text) == ["Your reply wasn't sent. Its pane is closed."] && told.first?.action.title == "Copy")
        #expect(rig.compose.slots.count == 0)
        rig.compose.prune()
        held?()
        #expect(told.count == 1)
    }

    /// Emptied by hand, a draft is another one, also when only files come next. What was shared into
    /// it still goes with the message that is sent.
    @Test func anEmptiedDraftLeavesOnlyWhatWasSharedIntoIt() {
        let slot = ComposeSlot(), shared = UUID()
        slot.replyEnded(ComposeDraft(text: "yes", joined: [shared], maybeTyped: true), .unsure, for: FrontProgram(pid: 71, name: "claude"))
        let first = slot.draft.id
        slot.text = ""
        let next = slot.draft.next
        #expect(next.maybeTyped == nil && next.recipient == nil && next.id != first && next.joined == [shared])
        slot.text = "another"
        #expect(slot.draft.maybeTyped == nil && slot.draft.id != first && slot.startSend().joined == [shared])
    }

    @Test func theScreenIsReadRowByRowWithItsCursor() {
        // Four rows on a screen of three: the first is history.
        #expect(GhosttyInputRows.read(vt: "old\r\nb\r\n\u{1b}[1m> 日本x y\u{1b}[0m\r\n\u{1b}[2;7H", cols: 10, rows: 3)
            == ScreenRows(rows: ["b", "> 日本x y", ""], row: 1, before: "> 日本", after: "x y"))
        // Blank rows above, at the top too, and nothing before the cursor in its row.
        #expect(GhosttyInputRows.read(vt: "\r\na\r\n\r\nb\u{1b}[3;1H", cols: 10, rows: 5)
            == ScreenRows(rows: ["", "a", "", "b", ""], row: 2, before: "", after: ""))
        // Behind a full row's last cell, and a line over two rows.
        #expect(GhosttyInputRows.read(vt: "abcde", cols: 5, rows: 2) == ScreenRows(rows: ["abcde", ""], row: 0, before: "abcde", after: ""))
        #expect(GhosttyInputRows.read(vt: "abcdefg", cols: 5, rows: 2) == ScreenRows(rows: ["abcde", "fg"], row: 1, before: "fg", after: ""))
        #expect(GhosttyInputRows.read(vt: "a", cols: 0, rows: 2) == nil)
        // A hint is what stands faint from the cursor on, as Codex draws it, or with the agent's own cursor on its first cell.
        for (hint, drawn) in [(true, "\u{1b}[2mAsk Codex\u{1b}[22m"), (true, "\u{1b}[7mA\u{1b}[27;2msk Codex\u{1b}[22m"), (false, "Ask Codex"),
                              (false, "\u{1b}[2mAsk\u{1b}[22m Codex"), (false, "A"), (false, "")] {
            let read = GhosttyInputRows.read(vt: "\u{1b}[1m›\u{1b}[22m \(drawn)\u{1b}[1;3H", cols: 20, rows: 2)
            #expect(read?.hint == hint && read?.row == 0, "\(drawn)")
        }
    }

    // MARK: Over a real connection

    /// What the fake server's pane shows, changed by what is typed. Used on the server's queue
    /// and by the test, so it has a lock.
    private final class Pane: @unchecked Sendable {
        private let lock = NSLock()
        private var input = ""
        /// The paste is ignored.
        let deaf: Bool

        init(deaf: Bool = false, input: String = "") {
            self.deaf = deaf
            self.input = input
        }

        func type(_ data: String) {
            if data.hasPrefix("\u{15}") { lock.withLock { input = "" } }
            guard !deaf, data.hasPrefix("\u{1b}[200~") else { return }
            lock.withLock { input += data.dropFirst(6).dropLast(6) }
        }

        /// As `terminal.format` writes it: a row of history, then a screen of four.
        var screen: String {
            let input = lock.withLock { self.input }
            let rule = String(repeating: "─", count: 40)
            return "old\r\n\(rule)\r\n❯\u{A0}\(input)\r\n\(rule)\r\n  ⏸ manual mode on\u{1b}[2;\(3 + input.count)H"
        }
    }

    /// `pieces`: the output is longer than one answer, and is read from its end.
    private func world(_ pane: Pane, pieces: Bool = false) async throws -> (GlanceActionsTests.World, WatchAction.Target) {
        let w = try await GlanceActionsTests.World()
        w.fake.reply(GlanceActionsTests.status, ["records": [Self.record]])
        w.fake.reply("com.superlogical.terminal.process", ["foreground": Self.claude, "ancestors": [Self.zsh]])
        w.fake.reply("com.superlogical.terminal.modes",
                     ["screen": "primary", "modes": [["name": "bracketed_paste", "number": 2004, "set": true] as JSONObject]])
        w.fake.reply("com.superlogical.terminal.size", ["columns": 40, "rows": 4])
        // Its end starts inside a character.
        let long = String(repeating: "─", count: ActionCalls.screenWindow / 3) + "x\r\n"
        w.fake.onRequest { request in
            let all = long + pane.screen, total = all.utf8.count
            switch request.method {
            case GlanceActionsTests.write:
                pane.type(request.payload.obj("args")?.str("data") ?? "")
                return .result([:])
            case "com.superlogical.terminal.format":
                return .result(pieces ? ["content": "─", "id": 7, "total": total] : ["content": pane.screen])
            case "com.superlogical.terminal.blob_read":
                let from = request.payload.obj("args")?.int("offset") ?? 0
                return .result(["data": String(decoding: Array(all.utf8)[from...], as: UTF8.self), "total": total])
            default: return nil
            }
        }
        var target = w.action().target
        target.record = ""
        target.at = Self.at
        target.fp = Self.info["fp"]!
        return (w, target)
    }

    private func typed(_ w: GlanceActionsTests.World) -> [String] { w.writes.compactMap { $0.obj("args")?.str("data") } }

    @Test func inTheBackgroundOneShortConnectionLooksAndTypes() async throws {
        for (deaf, pieces) in [(false, false), (false, true), (true, false)] {
            let (w, target) = try await world(Pane(deaf: deaf), pieces: pieces)
            defer { w.fake.stop() }
            let end = await w.actions().reply("hello", id: "1", to: target, mayWrite: { true }, leaving: {})
            // A pane that never shows the text gets no Return.
            #expect(end == (deaf ? .typed : .sent), "\(deaf) \(pieces)")
            #expect(w.fake.helloCount == 1 && w.started.isEmpty)
            #expect(typed(w) == ["\u{1b}[200~hello\u{1b}[201~"] + (deaf ? [] : ["\r"]))
        }
    }

    @Test func overARealConnectionTheFieldIsClearedForTheReply() async throws {
        let (w, target) = try await world(Pane(input: "half typed"))
        defer { w.fake.stop() }
        #expect(await w.actions().reply("hello", id: "1", to: target, mayWrite: { true }, leaving: {}) == .sent)
        #expect(typed(w) == ["\u{15}\u{15}", "\u{1b}[200~hello\u{1b}[201~", "\r"])
        // Typed in that pane on this phone since the first look: the field is left alone.
        let (other, there) = try await world(Pane(input: "half typed"))
        defer { other.fake.stop() }
        let end = await other.actions().reply("hello", id: "1", to: there, mayWrite: {
            other.server.control.inputActivity.noteTyped(in: there.block)
            return true
        }, leaving: {})
        #expect(end == .movedOn && typed(other).isEmpty)
    }

    /// The connection drops in the pause before the second look: the job ends there, and none is made again.
    @Test func aConnectionThatDropsDuringAReplyIsNotMadeAgain() async throws {
        let (w, target) = try await world(Pane(input: "half typed"))
        defer { w.fake.stop() }
        var parts = GlanceActions.Parts()
        (parts.readLimit, parts.lookLimit, parts.replyLimit) = (60, 60, 600)
        let pause = parts.clearPause, fake = w.fake
        // The first wait after a drop would end within a second.
        parts.sleep = { seconds in
            guard seconds == pause else {
                try? await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
                return
            }
            fake.dropAll()
            try? await Task.sleep(nanoseconds: 2_500_000_000)
        }
        let actions = GlanceActions(parts: parts)
        actions.enabled = { true }
        actions.channel = { [model = w.model] in model.actionChannel(to: $0, fromNotification: $1) }
        #expect(await actions.reply("hello", id: "1", to: target, mayWrite: { true }, leaving: {}) == .unreachable)
        #expect(w.fake.helloCount == 1 && typed(w).isEmpty)

        // The same for the connection that asks a Beacon.
        let short = w.model.shortHelper(w.server)
        #expect(await short.connect())
        fake.dropAll()
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        #expect(w.fake.helloCount == 2 && short.connection(w.server.id) == nil)
        short.close()
    }

    /// The person opens the app while the short connection waits for the text to show, and types
    /// there: that is the app's own connection, and Return would send theirs too.
    @Test func whatIsTypedOverAnotherConnectionHoldsReturnBack() async throws {
        let (w, target) = try await world(Pane())
        defer { w.fake.stop() }
        let end = await w.actions().reply("hello", id: "1", to: target, mayWrite: { true }, leaving: {
            w.server.control.inputActivity.noteTyped(in: target.block)
        })
        #expect(end == .typed && typed(w).count == 1)
    }

    /// The same before the text went, while the first look was under way: then not even that goes.
    @Test func whatIsTypedDuringTheFirstLookHoldsTheReplyBack() async throws {
        for live in [false, true] {
            let (w, target) = try await world(Pane())
            defer { w.fake.stop() }
            let activity = w.server.control.inputActivity
            if live { try await w.server.control.connect() }
            defer { w.server.control.disconnect() }
            let channel: ActionChannel = live ? LiveActionChannel(w.server)
                : OneShotActionChannel(control: RexControl(address: w.address, client: ClientInfo(name: "t", version: "0", label: "t"))) { activity }
            let look = Task { @MainActor in await channel.look(session: target.session, block: target.block) }
            // The look has begun, and its answers are still to come.
            await Task.yield()
            activity.noteTyped(in: target.block)
            #expect(await look.value != nil)
            #expect(await channel.write("text", session: target.session, block: target.block, within: 60) { true } == .refused, "live \(live)")
            #expect(typed(w).isEmpty)
            channel.close()
        }
    }

    /// Compose's message is being saved: a key from the watch or a notification doesn't go before it,
    /// nor one whose read of the pane began before it.
    @Test func aMessageThatIsBeingSavedHoldsAKeyBack() async throws {
        for live in [false, true] {
            let (w, target) = try await world(Pane())
            defer { w.fake.stop() }
            let activity = w.server.control.inputActivity
            if live { try await w.server.control.connect() }
            defer { w.server.control.disconnect() }
            func key(_ meanwhile: () -> Void) async -> TerminalStream.Delivery {
                let channel: ActionChannel = live ? LiveActionChannel(w.server)
                    : OneShotActionChannel(control: RexControl(address: w.address, client: ClientInfo(name: "t", version: "0", label: "t"))) { activity }
                defer { channel.close() }
                _ = await channel.statuses(session: target.session, block: target.block)
                meanwhile()
                return await channel.write("\r", session: target.session, block: target.block, within: 60) { true }
            }
            let saving = activity.expect(in: target.block)
            #expect(await key {} == .refused, "live \(live)")
            saving.end()
            #expect(await key { activity.expect(in: target.block).end() } == .refused, "live \(live)")
            #expect(typed(w).isEmpty)
            // The same for a key from an agent's row, which has a guard of its own.
            if live {
                let row = LiveActionChannel(w.server) { nil }
                _ = await row.statuses(session: target.session, block: target.block)
                activity.expect(in: target.block).end()
                #expect(await row.write("\r", session: target.session, block: target.block, within: 60) { true } == .refused)
                #expect(typed(w).isEmpty)
            }
            #expect(await key {} == .delivered, "live \(live)")
        }
    }

    /// A key of this phone that is still on its way may open a picker: nothing is typed behind it.
    @Test func inputStillOnItsWayHoldsTheReplyBack() async throws {
        let (w, target) = try await world(Pane())
        defer { w.fake.stop() }
        // No connection yet: the key waits in the stream.
        let stream = TerminalStream(control: w.server.control, sessionID: "session:1", blockID: "block:1a")
        stream.start()
        stream.fence.reset()
        stream.send(text: "x")
        #expect(w.server.control.inputActivity.busy(in: target.block))
        let end = await w.actions().reply("hello", id: "1", to: target, mayWrite: { true }, leaving: {})
        #expect(end == .written && !typed(w).contains { $0.contains("hello") })
        stream.stop()
    }

    /// The person types in the pane between the reply and its Return: that Return would send
    /// theirs. Also in a stream that came only after the reply, or that is gone again.
    @Test func whatIsTypedOnThePhoneMeanwhileHoldsReturnBack() async throws {
        let (w, _) = try await world(Pane())
        defer { w.fake.stop() }
        try await w.server.control.connect()
        defer { w.server.control.disconnect() }
        func open() -> TerminalStream {
            let stream = TerminalStream(control: w.server.control, sessionID: "session:1", blockID: "block:1a")
            stream.start()
            stream.fence.reset()
            return stream
        }
        func write(_ channel: LiveActionChannel, _ text: String) async -> TerminalStream.Delivery {
            await channel.write(text, session: "session:1", block: "block:1a", within: 60) { true }
        }
        for (late, types, leaves) in [(false, false, false), (false, true, false), (true, false, false), (true, true, false), (true, true, true)] {
            let channel = LiveActionChannel(w.server)
            var stream = late ? nil : open()
            #expect(await channel.look(session: "session:1", block: "block:1a") != nil)
            #expect(await write(channel, "text") == .delivered)
            if late { stream = open() }
            if types { stream?.send(text: "x") } else { stream?.send(report: Array("\u{1b}[I".utf8)) }
            if leaves { stream?.stop() }
            #expect(await write(channel, "\r") == (types ? .refused : .delivered), "\(late) \(types) \(leaves)")
            stream?.stop()
        }
    }
}
