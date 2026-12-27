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

    static func look(_ text: String = "│ >  │", record: JSONObject = Self.record, front: JSONObject = Self.claude, parents: [JSONObject] = [Self.zsh],
                     paste: Bool? = true) -> PaneLook {
        PaneLook(statuses: ["": ProgramStatus(record)], programs: PaneLook.Programs(["foreground": front, "ancestors": parents]),
                 takesPaste: paste, text: text)
    }

    static func with(_ changes: JSONObject) -> JSONObject { record.merging(changes) { $1 } }

    static func reply(_ text: String = "now fix the docs", delivered: Date = NotificationActionsTests.delivered) -> PushActionResponse {
        PushActionResponse(action: PushAction.reply, request: "1a-done", delivered: delivered, title: "Claude · api", subtitle: "work",
                           thread: NotificationActionsTests.address, info: info, text: text)
    }

    /// A pane that shows the text once it was pasted.
    static func channel(_ looks: [PaneLook?] = [Self.look(), Self.look("│ > now fix the │\n│ docs │")]) -> FakeChannel {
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
        #expect(rig.seen.removed == [["1a-done", Self.word()]] && rig.seen.replaced.isEmpty && rig.seen.handled == 1)
        #expect(draft(rig).isEmpty)
        // The same response again types nothing and changes nothing.
        await rig.handle(Self.reply())
        #expect(rig.channel?.written.count == 2 && rig.seen.replaced.isEmpty && rig.seen.handled == 2)
    }

    @Test func theAgentMayRunUnderItsLauncherAndDrawLate() async {
        let codex: JSONObject = ["pid": 72, "name": "codex"], node: JSONObject = ["pid": 71, "name": "node", "script": "/x/codex.js"]
        let record = Self.with(["owner": ["pid": 71, "name": "node"] as JSONObject])
        func look(_ text: String) -> PaneLook { Self.look(text, record: record, front: codex, parents: [node, Self.zsh]) }
        let rig = Rig(channel: Self.channel([look(""), look(""), look("> now fix the docs")]))
        await rig.handle(Self.reply())
        #expect(rig.channel?.written == [Self.typed, "\r"])
    }

    // MARK: Not sent

    @Test func whatIsNotThatAgentWithThatResultGetsNothingAndTheTextIsADraft() async {
        let ssh: JSONObject = ["pid": 80, "name": "ssh"], vim: JSONObject = ["pid": 81, "name": "vim"]
        let moved = "Not sent: the agent has moved on. Your reply is a draft in its pane."
        let unsure = "Not sent: couldn't check that the agent is still there. Your reply is a draft in its pane."
        var textless = Self.look()
        textless.text = nil
        var programless = Self.look()
        programless.programs = nil
        let cases: [(String, PaneLook?, String)] = [
            ("the same words in a later report", Self.look(record: Self.with(["updated_at": "2026-12-27T10:05:00Z"])), moved),
            ("other words", Self.look(record: Self.with(["msg": "Done."])), moved),
            ("a failure with the same words", Self.look(record: Self.with(["state": "error"])), moved),
            ("a question", Self.look(record: Self.with(["state": "blocked"])), moved),
            ("it works", Self.look(record: Self.with(["state": "working"])), moved),
            ("a shell in front", Self.look(front: Self.zsh, parents: []), moved),
            ("ssh in front", Self.look(front: ssh), moved),
            ("an editor the agent started", Self.look(front: vim, parents: [Self.claude, Self.zsh]), moved),
            ("the same agent started again", Self.look(front: ["pid": 99, "name": "claude"]), moved),
            ("the old id, another agent", Self.look(front: ["pid": 71, "name": "codex"]), moved),
            ("no bracketed paste", Self.look(paste: false), moved),
            ("modes not told", Self.look(paste: nil), unsure),
            ("no owner told", Self.look(record: Self.with(["owner": NSNull()])), unsure),
            ("no processes told", programless, unsure),
            ("no text told", textless, unsure),
            ("no answer", nil, "Not sent: the computer couldn't be reached. Your reply is a draft in its pane."),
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

    @Test func theWordAboutAReplyIsQuietAndOpensThePane() async throws {
        let rig = Rig(channel: Self.channel([nil]))
        await rig.handle(Self.reply())
        let word = try #require(rig.seen.replaced.first), content = word.content
        // Of its own: the agent's next result, under the push's identifier, doesn't replace it.
        #expect(word.identifier == Self.word() && content.title == "Claude · api")
        #expect(content.categoryIdentifier == "AGENT_REPLY_KEPT" && content.interruptionLevel == .passive && content.sound == nil)
        #expect(PushRoute(userInfo: content.userInfo)?.blockID == "block:1a")
        // It was due by itself too, had the app ended first.
        #expect(rig.seen.scheduled.map(\.identifier) == [Self.word()] && rig.seen.log.contains("schedule 60"))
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
        let shown = "> now fix the docs"
        let cases: [(String, PaneLook?)] = [
            ("the agent ended", Self.look(shown, front: Self.zsh, parents: [])),
            ("another agent", Self.look(shown, front: ["pid": 99, "name": "claude"])),
            ("a question came", Self.look(shown, record: Self.with(["state": "blocked"]))),
            ("a later report", Self.look(shown, record: Self.with(["updated_at": "2"]))),
            ("the paste mode went off", Self.look(shown, paste: false)),
            ("no answer", nil),
            ("a menu that ignores it", Self.look()),
        ]
        for (name, after) in cases {
            let rig = Rig(channel: Self.channel([Self.look(), after]))
            await rig.handle(Self.reply())
            #expect(rig.channel?.written == [Self.typed], "\(name)")
            // It arrived: it is no draft, or it could be sent twice.
            #expect(draft(rig).isEmpty && rig.seen.replaced.map(\.body) == [NotificationCopy.replyTyped], "\(name)")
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
            #expect(rig.seen.replaced.map(\.body) == [NotificationCopy.replyUnknown] && draft(rig).isEmpty)
            // Another reply to the same result right after is held back, and kept.
            await rig.handle(Self.reply("again"))
            #expect(draft(rig) == "again" && rig.channel?.written.contains { $0.contains("again") } == false)
        }
    }

    @Test func aWriteThatNeverLeftOrWasRefusedGivesTheTextBack() async {
        for delivery in [TerminalStream.Delivery.unsent, .refused] {
            let rig = Rig(channel: Self.channel())
            rig.channel?.deliveries = [delivery]
            await rig.handle(Self.reply())
            #expect(rig.channel?.written == [Self.typed] && draft(rig) == "now fix the docs")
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
        for _ in 0..<100 where draft(rig).isEmpty { await Task.yield() }
        #expect(draft(rig) == "now fix the docs")
    }

    @Test func whenTheTimeRunsOutAfterTheTextLeftReturnNeverLeaves() async {
        let rig = Rig(channel: Self.channel())
        rig.channel?.beforeWrite = { if rig.channel?.written.count == 1 { rig.seen.expire?() } }
        await rig.handle(Self.reply())
        #expect(rig.channel?.written == [Self.typed])
        #expect(rig.seen.posted.map(\.body) == [NotificationCopy.replyUnknown])
    }

    // MARK: On disk

    /// What a launch finds after iOS ended the app at each step: before the text left it is a draft,
    /// from then on never again, and the same tap delivered to the next launch types nothing.
    @Test func thePhaseIsOnDiskBeforeEachWrite() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("replies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        func files() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }
        let id = ReplySender.id(tap: PushAction.actionID(request: "1a-done", delivered: NotificationActionsTests.delivered, action: "REPLY"),
                                text: "now fix the docs")
        var steps: [Bool] = []
        let copies = [folder.appendingPathExtension("0"), folder.appendingPathExtension("1")]
        defer { for c in copies { try? FileManager.default.removeItem(at: c) } }
        let rig = Rig(channel: Self.channel(), compose: ComposeIntake(store: DraftStore(folder: folder)))
        rig.channel?.beforeWrite = {
            let saved = (try? String(contentsOf: folder.appendingPathComponent("drafts.json"), encoding: .utf8)) ?? ""
            #expect(saved.contains("now fix the docs"))
            try? FileManager.default.copyItem(at: folder, to: copies[steps.count])
            steps.append(files().contains("sent-\(id.uuidString)"))
        }
        await rig.handle(Self.reply())
        #expect(steps == [false, true])
        #expect(files() == ["drafts.json"], "no mark is left")

        for (n, text, words) in [(0, "now fix the docs", "Not sent: the computer couldn't be reached. Your reply is a draft in its pane."),
                                 (1, "", NotificationCopy.replyUnknown)] {
            var said: [String] = []
            let next = Rig(channel: Self.channel(), compose: ComposeIntake(store: DraftStore(folder: copies[n]), say: { said.append($0) }))
            await next.handle(Self.reply())
            #expect(next.channel?.calls.isEmpty == true, "\(n)")
            #expect(draft(next) == text && next.seen.replaced.map(\.body) == [words], "\(n)")
            // Said once the app shows, not to nobody.
            #expect(said.isEmpty)
            next.compose.load()
            #expect(said == (n == 1 ? [Messages.sentUnknown] : []))
        }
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

    @Test func theEchoIsOneMoreThanBefore() {
        #expect(EchoCheck.shows("yes", before: "say yes", after: "say yes\n> yes"))
        #expect(!EchoCheck.shows("yes", before: "say yes", after: "say yes\n> "))
        #expect(EchoCheck.shows("please fix the documentation now", before: "", after: "│ > please fix the docum │\n│   entation now       │"))
        #expect(EchoCheck.shows("a long one", before: "[Pasted text #1]", after: "[Pasted text #1] [Pasted text #2 +3 lines]"))
        #expect(!EchoCheck.shows("a long one", before: "[Pasted text #1]", after: "[Pasted text #1]"))
    }

    // MARK: Over a real connection

    @Test func inTheBackgroundOneShortConnectionLooksAndTypes() async throws {
        let w = try await GlanceActionsTests.World()
        defer { w.fake.stop() }
        w.fake.reply(GlanceActionsTests.status, ["records": [Self.record]])
        w.fake.reply("com.superlogical.terminal.process", ["foreground": Self.claude, "ancestors": [Self.zsh]])
        w.fake.reply("com.superlogical.terminal.modes",
                     ["screen": "primary", "modes": [["name": "bracketed_paste", "number": 2004, "set": true] as JSONObject]])
        w.fake.reply("com.superlogical.terminal.format", ["content": "> "])
        var target = w.action().target
        target.record = ""
        target.at = Self.at
        target.fp = Self.info["fp"]!
        // The pane never shows the text: Return is held back.
        let end = await w.actions().reply("hello", id: "1", to: target, mayWrite: { true }, leaving: {})
        #expect(end == .typed)
        #expect(w.fake.helloCount == 1 && w.started.isEmpty)
        #expect(w.writes.compactMap { $0.obj("args")?.str("data") } == ["\u{1b}[200~hello\u{1b}[201~"])
    }

    /// The person types in the pane between the reply and its Return: that Return would send theirs.
    @Test func whatIsTypedOnThePhoneMeanwhileHoldsReturnBack() async throws {
        let w = try await GlanceActionsTests.World()
        defer { w.fake.stop() }
        try await w.server.control.connect()
        defer { w.server.control.disconnect() }
        for types in [false, true] {
            let stream = TerminalStream(control: w.server.control, sessionID: "session:1", blockID: "block:1a")
            stream.start()
            defer { stream.stop() }
            stream.fence.reset()
            w.fake.forget()
            let channel = LiveActionChannel(w.server)
            #expect(await channel.write("text", session: "session:1", block: "block:1a", within: 60) { true } == .delivered)
            if types { stream.send(text: "x") }
            let entered = await channel.write("\r", session: "session:1", block: "block:1a", within: 60) { true }
            #expect(entered == (types ? .refused : .delivered))
        }
    }
}
