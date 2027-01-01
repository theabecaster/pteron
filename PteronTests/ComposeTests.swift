import Testing
import UIKit
@testable import RexKit
@testable import Pteron

@MainActor
private final class Spy: TerminalEngineDelegate {
    var sent: [[UInt8]] = []
    func engineGridChanged(cols: Int, rows: Int) {}
    func engineSend(_ bytes: [UInt8]) { sent.append(bytes) }
}

private func b(_ s: String) -> [UInt8] { Array(s.utf8) }

/// Compose (docs/terminal.md, Compose): what Send writes, the draft per pane, the card's size,
/// and keys typed with the bar's modifiers.
@MainActor
struct ComposeTests {
    private final class Writes {
        var all: [(bytes: [UInt8], then: [UInt8])] = []
        /// Asks whether the newest write may leave, and says what became of it, as the stream does.
        var still: (@MainActor () -> Bool)?
        var end: (@MainActor (TerminalStream.Delivery) -> Void)?
        /// What the host takes for its stream's moment: a connected stream that is up to date.
        var stamp = InputStamp(raises: 1, fenced: false, connection: 1, connected: true, input: 1, losses: 0)
        /// The table of the host's slot, which only the app holds.
        var slots: ComposeSlots?
    }

    private func makeHost(_ setup: String = "", control: RexControl? = nil) -> (TerminalHost, Writes, Spy) {
        let control = control ?? RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let host = TerminalHost(stream: TerminalStream(control: control, sessionID: "s", blockID: "b"), sizing: .mirror,
                                fontSize: 12, theme: ThemeStore.fallback)
        if !setup.isEmpty {
            host.term.feed(text: setup)
            host.term.core.sync()
        }
        let writes = Writes()
        host.composeWrite = { bytes, then, still, ended in
            writes.all.append((bytes, then))
            writes.still = still
            writes.end = ended
        }
        host.inputStamp = { writes.stamp }
        host.isCurrent = { true }
        let spy = Spy()
        host.term.engineDelegate = spy
        return (host, writes, spy)
    }

    private func type(_ host: TerminalHost, _ text: String) {
        host.keyBar.compose.field.text = text
        host.keyBar.compose.textViewDidChange(host.keyBar.compose.field)
    }

    private nonisolated static let bracketed = "\u{1b}[?2004h"

    @Test func aLineToAShellIsItsTextThenReturnAlone() {
        let (host, writes, _) = makeHost()
        host.openCompose()
        type(host, "ls -la")
        #expect(host.composeSlot.text == "ls -la")
        host.sendCompose()
        #expect(writes.all.count == 1)
        #expect(writes.all.first?.bytes == b("ls -la"))
        #expect(writes.all.first?.then == [0x0d])
        #expect(host.keyBar.compose.field.text.isEmpty, "the field is empty after a send")
        #expect(host.composeSlot.text.isEmpty)
    }

    /// Text for one agent never reaches the shell or the agent that came after it.
    @Test func aMessageForAnAgentGoesToNoOtherProgram() {
        let (host, writes, _) = makeHost()
        let agent = FrontProgram(pid: 7, name: "claude")
        let intake = ComposeIntake(), key = TerminalHostPool.Key(server: UUID(), session: "s", block: "b")
        host.composeSlot = intake.slots.slot(for: key)
        type(host, "Hello.")
        host.composeSlot.text = "Hello."
        #expect(intake.add(DraftItem(pieces: [.text("Line one.\nLine two.")]), for: agent, to: key) == .added)
        #expect(host.composeSlot.text == "Hello.\n\nLine one.\nLine two.")
        #expect(intake.add(DraftItem(pieces: [.text("x")]), for: FrontProgram(pid: 8, name: "claude"), to: key) == .otherAgent)

        var now: FrontProgram? = nil
        host.composeAgent = { now }
        host.confirmPaste = { _, _ in Issue.record("nothing to ask: it goes nowhere") }
        host.sendCompose()
        now = FrontProgram(pid: 8, name: "claude")
        host.sendCompose()
        // The agent leaves while the question is up.
        now = agent
        host.confirmPaste = { _, answer in
            now = nil
            answer(true)
        }
        host.sendCompose()
        #expect(writes.all.isEmpty && host.composeSlot.text.hasPrefix("Hello."), "the draft stays")

        now = agent
        host.confirmPaste = { _, answer in answer(true) }
        host.sendCompose()
        #expect(writes.all.count == 1 && host.composeSlot.draft.recipient == nil)

        // It waits behind other input, and the agent quits before its turn comes.
        #expect(writes.still?() == true)
        now = nil
        #expect(writes.still?() == false)
        writes.end?(.unsent)
        #expect(host.composeSlot.draft.recipient == agent && host.composeSlot.text.hasSuffix("Line two."), "the draft is back, for the same one")
        #expect(Notice.shared.message == Messages.agentGone)
        Notice.shared.dismiss()
    }

    @Test func anEmptiedDraftIsForNobody() {
        let slot = ComposeSlot()
        slot.text = "a"
        slot.draft.recipient = FrontProgram(pid: 7, name: "claude")
        slot.text = "ab"
        #expect(slot.draft.recipient != nil)
        slot.text = ""
        #expect(slot.draft.recipient == nil)
    }

    @Test func onlyAKnownAgentInFrontIsOne() {
        func meta(_ name: String?, _ pid: Int?, owner: (pid: Int, name: String?)? = nil) -> BlockMeta {
            var m = BlockMeta()
            (m.foreground, m.foregroundPID) = (name, pid)
            if let owner { m.statuses["r"] = ProgramStatus(["state": "idle", "app": "x", "owner": ["pid": owner.pid, "name": owner.name as Any? ?? NSNull()] as JSONObject]) }
            return m
        }
        #expect(FrontProgram.agent(meta("claude", 7)) == FrontProgram(pid: 7, name: "claude"))
        #expect(FrontProgram.agent(meta("robot", 7, owner: (7, "robot"))) == FrontProgram(pid: 7, name: "robot"))
        #expect(FrontProgram.agent(meta("robot", 7, owner: (6, "robot"))) == nil)
        #expect(FrontProgram.agent(meta("robot", 7, owner: (7, "x"))) == nil, "another program had this number")
        #expect(FrontProgram.agent(meta("robot", 7, owner: (7, nil))) == nil)
        #expect(FrontProgram.agent(meta("zsh", 7, owner: (7, "zsh"))) == nil)
        #expect(FrontProgram.agent(meta("claude", nil)) == nil)
    }

    @Test func sendClosesComposeAsItsKeyDoesAndClearsTheDraft() {
        let (host, writes, _) = makeHost()
        host.openCompose()
        type(host, "make test")
        host.sendCompose()
        #expect(writes.all.count == 1)
        #expect(!host.composeSlot.open && !host.keyBar.composeOpen && !host.term.composeOpen, "closed as ✎ closes it")
        #expect(host.keyBar.compose.isHidden)
        #expect(host.composeSlot.text.isEmpty && host.keyBar.compose.field.text.isEmpty)
        // Declined: nothing went, so compose stays open with the draft.
        var answered = false
        host.confirmPaste = { _, answer in answered = true; answer(false) }
        host.openCompose()
        type(host, "echo a\necho b")
        host.sendCompose()
        #expect(answered && writes.all.count == 1)
        #expect(host.composeSlot.open && host.composeSlot.text == "echo a\necho b")
    }

    @Test func aSendTheFenceDroppedOpensComposeAgainWithIt() {
        let (host, writes, _) = makeHost()
        host.openCompose()
        type(host, "keep me")
        host.sendCompose()
        #expect(!host.composeSlot.open)
        writes.end?(.unsent)
        #expect(host.composeSlot.open && host.keyBar.composeOpen, "open again")
        #expect(host.keyBar.compose.field.text == "keep me" && host.composeSlot.text == "keep me")
    }

    @Test func aMessageToAnAgentIsABracketedPasteThenReturn() {
        let (host, writes, _) = makeHost(Self.bracketed)
        type(host, "fix the tests")
        host.sendCompose()
        #expect(writes.all.map(\.bytes) == [b("\u{1b}[200~fix the tests\u{1b}[201~")])
        #expect(writes.all.map(\.then) == [[0x0d]])
        // Several lines are one paste, one write.
        type(host, "first line\nsecond line")
        host.sendCompose()
        #expect(writes.all.last?.bytes == b("\u{1b}[200~first line\nsecond line\u{1b}[201~"))
    }

    @Test func longTextEmojiAndCJKGoAsOneWriteOfTheirBytes() {
        let (host, writes, _) = makeHost(Self.bracketed)
        let text = String(repeating: "x", count: 9_996) + "😀漢字"
        #expect(text.count == 9_999)
        type(host, text)
        host.sendCompose()
        #expect(writes.all.count == 1)
        #expect(writes.all.first?.bytes == b("\u{1b}[200~") + b(text) + b("\u{1b}[201~"))
    }

    @Test func severalLinesWithoutBracketedPasteAreAskedAboutFirst() {
        let (host, writes, _) = makeHost()
        var asked: [String] = []
        var yes = false
        host.confirmPaste = { text, answer in
            asked.append(text)
            answer(yes)
        }
        type(host, "echo a\necho b")
        host.sendCompose()
        #expect(asked == ["echo a\necho b"])
        #expect(writes.all.isEmpty, "declined: nothing sent")
        #expect(host.keyBar.compose.field.text == "echo a\necho b", "and the draft stays")
        yes = true
        host.sendCompose()
        #expect(writes.all.map(\.bytes) == [b("echo a\recho b")], "each line end is Return, as a paste's")
        #expect(host.keyBar.compose.field.text.isEmpty)
    }

    @Test func anEmptyFieldSendsNothing() {
        let (host, writes, _) = makeHost()
        host.sendCompose()
        #expect(writes.all.isEmpty)
    }

    @Test func aMessageTheFenceDroppedComesBackIntoAnEmptyField() {
        let (host, writes, _) = makeHost()
        type(host, "keep me")
        host.sendCompose()
        #expect(host.keyBar.compose.field.text.isEmpty)
        writes.end?(.unsent)
        #expect(host.keyBar.compose.field.text == "keep me")
        #expect(host.composeSlot.text == "keep me")
        writes.end = nil
        // All of it was refused: nothing arrived.
        host.sendCompose()
        writes.end?(.refused)
        #expect(host.composeSlot.text == "keep me")
    }

    /// It may have arrived, or did in part: it is the draft again and says so. Compose doesn't open
    /// over what the person does, and the notice says that the pane has to be looked at.
    @Test func aMessageThatMayHaveArrivedIsADraftThatSaysSo() {
        let (host, writes, _) = makeHost()
        defer { Notice.shared.dismiss() }
        for (end, words) in [(TerminalStream.Delivery.delivered, nil), (.unknown, Messages.messageUnknown),
                             (.partial, Messages.messagePartly)] as [(TerminalStream.Delivery, String?)] {
            Notice.shared.show("before", style: .neutral)
            type(host, "gone")
            host.openCompose()
            host.sendCompose()
            #expect(host.composeSlot.draft.maybeTyped == nil)
            writes.end?(end)
            #expect(host.composeSlot.text == (words == nil ? "" : "gone") && host.composeSlot.unsent.isEmpty)
            #expect(host.composeSlot.draft.maybeTyped == (words == nil ? nil : true) && host.keyBar.compose.maybeTyped == (words != nil))
            #expect(!host.composeSlot.open && host.keyBar.hasDraft == (words != nil))
            #expect(Notice.shared.message == words ?? "before")
            // Emptied by hand, the line goes with it.
            type(host, "")
            #expect(!host.keyBar.compose.maybeTyped)
        }
    }

    /// Its session closed meanwhile: there is no Compose it could be in.
    @Test func aMessageWhosePaneIsGoneIsNotSaidToBeInCompose() {
        let (host, writes, _) = makeHost()
        defer { Notice.shared.dismiss() }
        let slots = ComposeSlots(), key = TerminalHostPool.Key(server: UUID(), session: "s", block: "b")
        host.composeSlot = slots.slot(for: key)
        type(host, "gone")
        host.sendCompose()
        slots.keep(servers: []) { _ in nil }
        writes.end?(.unknown)
        #expect(host.composeSlot.draft.isEmpty && Notice.shared.message == Messages.sentUnknown)
    }

    // MARK: On disk first

    /// The write of the drafts, held until a test lets it end.
    @MainActor private final class Disk {
        private var waiting: [CheckedContinuation<Bool, Never>] = []
        var asked = 0
        func write() async -> Bool {
            asked += 1
            return await withCheckedContinuation { waiting.append($0) }
        }
        func end(_ saved: Bool = true) {
            waiting.forEach { $0.resume(returning: saved) }
            waiting = []
        }
    }

    /// A host whose drafts are kept on `Disk`.
    private func keptHost() -> (TerminalHost, Writes, Spy, Disk) {
        let (host, writes, spy) = makeHost(), disk = Disk()
        let slots = ComposeSlots(keptIn: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        slots.secure = { await disk.write() }
        host.composeSlot = slots.slot(for: .init(server: UUID(), session: "s", block: "b"))
        // The host holds the slot, and the slot its table weakly.
        writes.slots = slots
        return (host, writes, spy, disk)
    }

    /// Nothing leaves before the message is on disk, and no key overtakes it: the pane takes none,
    /// and what is typed in the field is the next draft.
    @Test func noKeyOvertakesAMessageThatIsBeingSaved() async {
        let (host, writes, spy, disk) = keptHost()
        let activity = host.stream.control.inputActivity
        host.openCompose()
        type(host, "message")
        host.keyBar.fire("ctrl")
        host.sendCompose()
        #expect(await eventually { disk.asked == 1 })
        #expect(writes.all.isEmpty && host.composeSlot.open && host.composeSlot.text.isEmpty)
        #expect(activity.typed(in: "b") == 1 && activity.busy(in: "b"), "a reply from a notification sees that something is typed")
        host.keyBar.fire("enter")
        host.keyBar.fire("ctrl-c")
        host.term.insertText("x")
        #expect(host.term.canBecomeFirstResponder, "the keyboard stays")
        // With the bar's ctrl on it is not the message's either, and that uses the ctrl up.
        let card = host.keyBar.compose, none = NSRange(location: 0, length: 0)
        #expect(!card.textView(card.field, shouldChangeTextIn: none, replacementText: "c"))
        #expect(card.textView(card.field, shouldChangeTextIn: none, replacementText: "n"))
        #expect(host.performQueued([["action": "pane.send_key", "args": ["key": "enter"] as JSONObject]]) == 0)
        #expect(Notice.shared.message == Messages.actionBeforeMessage)
        Notice.shared.dismiss()
        type(host, "n")
        host.sendCompose()
        #expect(spy.sent.isEmpty && host.composeSlot.text == "n")
        disk.end()
        #expect(await eventually { writes.all.count == 1 })
        #expect(writes.all.first?.bytes == b("message") && disk.asked == 1)
        #expect(host.composeSlot.open && host.composeSlot.text == "n", "Compose stays with what is being written")
        #expect(!host.term.takesNothing && !activity.busy)
        host.keyBar.fire("enter")
        #expect(spy.sent.count == 1)
    }

    /// What doesn't come through the keyboard doesn't overtake it either: a late page action, which is a
    /// key on the alternate screen, a paste, a pick from the palette, a click. Scrolling the pane's own
    /// history is nothing typed, and the focus is still told.
    @Test(arguments: [true, false]) func nothingElseOvertakesAMessageThatIsBeingSaved(alternate: Bool) async {
        let (host, _, spy, disk) = keptHost()
        defer { Notice.shared.dismiss() }
        if alternate {
            host.term.feed(text: "\u{1b}[?1049h")
            host.term.core.sync()
        }
        type(host, "message")
        host.sendCompose()
        #expect(await eventually { disk.asked == 1 })
        for page in ["client.scroll.page_up", "client.scroll.page_down"] {
            #expect(AppAction.resolve(page, nil) != nil)
            Notice.shared.dismiss()
            #expect(host.performQueued([["action": page]]) == 0)
            #expect(Notice.shared.message == (alternate ? Messages.actionBeforeMessage : nil), "\(page)")
        }
        // The program went to the alternate screen right after the page action was let through.
        host.term.scrollPage(up: true, onAlternateScreen: false)
        host.paste("x")
        #expect(Notice.shared.message == Messages.messageGoesFirst)
        host.insertPath("/tmp/a ")
        host.performFromPalette(.paste)
        var ran: [Bool] = []
        host.runFromPalette("dev_layout", args: nil, title: "Dev Layout", run: ServerRun(left: {}, ended: { ran.append($0) })) { _ in }
        #expect(ran == [false] && Notice.shared.message == Messages.actionBeforeMessage)
        #expect(!host.engineSendReport(b("\u{1b}[<0;1;1M")))
        var clicked: [Bool] = []
        host.engineSendClick(b("\u{1b}[<0;1;1M"), hold: { 0 }, still: { true }, delivered: { clicked.append($0) })
        #expect(clicked == [false])
        #expect(spy.sent.isEmpty && !host.stream.hasPendingInput)
        #expect(host.engineSendReport(b("\u{1b}[O")))
        disk.end()
        #expect(await eventually { !host.term.saving })
        host.term.scrollPage(up: true)
        #expect(spy.sent.count == (alternate ? 1 : 0))
        #expect(host.engineSendReport(b("\u{1b}[<0;1;1M")), "as ever once the message went")
    }

    /// An action's answer comes late, under the tab's saved text: what it types would reach a program
    /// nobody sees. A page that scrolls the pane's own history is nothing typed.
    @Test(arguments: [true, false]) func aLateActionTypesNothingUnderTheSavedText(alternate: Bool) {
        let (host, _, spy, _) = keptHost()
        defer { Notice.shared.dismiss() }
        if alternate {
            host.term.feed(text: "\u{1b}[?1049h")
            host.term.core.sync()
        }
        host.setUnderSaved(true)
        let key: [JSONObject] = [["action": "pane.send_key", "args": ["key": "enter"] as JSONObject]]
        host.performQueued(key)
        #expect(spy.sent.isEmpty && Notice.shared.message == Messages.stillReconnecting)
        Notice.shared.dismiss()
        host.performQueued([["action": "client.scroll.page_up"]])
        #expect(spy.sent.isEmpty && Notice.shared.message == (alternate ? Messages.stillReconnecting : nil))
        host.setUnderSaved(false)
        host.performQueued(key)
        #expect(spy.sent.count == 1)
    }

    /// A folder's upload ends while a message is being saved: its paths would be part of the command.
    @Test func aFoldersPathsAreNotTypedBeforeAMessageThatIsBeingSaved() async throws {
        let (host, writes, model) = try fileHost(program: "zsh")
        defer { withExtendedLifetime(model) {}; Notice.shared.dismiss() }
        let files = try #require(host.files), server = files.server, spy = Spy()
        server.capabilities.record(method: FileMethod.listDir.full, host: nil, .present, serial: server.capabilities.serial)
        host.term.engineDelegate = spy
        let disk = Disk(), slots = ComposeSlots(keptIn: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        slots.secure = { await disk.write() }
        host.composeSlot = slots.slot(for: .init(server: UUID(), session: "s", block: "b"))
        writes.slots = slots
        type(host, "message")
        host.sendCompose()
        #expect(await eventually { disk.asked == 1 })
        files.insertSent(["/tmp/a"], done: "Sent a")
        #expect(spy.sent.isEmpty)
        #expect(Notice.shared.message == "Sent a." && Notice.shared.actionTitle == "Copy Path")
        disk.end()
        #expect(await eventually { writes.all.count == 1 })
        files.insertSent(["/tmp/a"], done: "Sent a")
        #expect(spy.sent == [b("/tmp/a ")], "typed as ever once the message went")
        #expect(!files.isParked())
        host.stream.park()
        #expect(files.isParked(), "a new send is refused there")
    }

    /// What can happen to a pane between the tap and the write.
    enum Since: CaseIterable { case fenceDown, fenceUp, reconnected, stopped, partArrived, otherProgram, locked, board, offScreen }

    /// Does it, and gives what undoes it.
    private func happens(_ since: Since, _ host: TerminalHost, _ writes: Writes) -> () -> Void {
        switch since {
        case .fenceDown: writes.stamp.fenced = false
        case .fenceUp:
            writes.stamp.raises += 1
            writes.stamp.fenced = true
        case .reconnected: writes.stamp.connection += 1
        case .stopped: writes.stamp.input += 1
        case .partArrived: writes.stamp.losses += 1
        case .otherProgram:
            host.files?.server.meta["b"]?.foreground = "vim"
            return { host.files?.server.meta["b"]?.foreground = "zsh" }
        case .locked:
            host.setLocked(true)
            return { host.setLocked(false) }
        case .board:
            host.setCovered(true)
            return { host.setCovered(false) }
        case .offScreen:
            let view = host.superview
            host.removeFromSuperview()
            return { view?.addSubview(host) }
        }
        return {}
    }

    /// The pane changes while a message is being saved: it isn't sent, and is in Compose. The same
    /// for a paste whose question is up.
    @Test(arguments: Since.allCases) func aMessageGoesOnlyToThePaneThePersonSaw(_ since: Since) async throws {
        let (host, writes, model) = try fileHost(program: "zsh")
        defer { withExtendedLifetime(model) {}; Notice.shared.dismiss() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 800))
        window.addSubview(host)
        let disk = Disk(), slots = ComposeSlots(keptIn: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        slots.secure = { await disk.write() }
        host.composeSlot = slots.slot(for: .init(server: UUID(), session: "s", block: "b"))
        writes.slots = slots
        writes.stamp.fenced = since == .fenceDown
        type(host, "message")
        host.sendCompose()
        #expect(await eventually { disk.asked == 1 })
        var undo = happens(since, host, writes)
        disk.end()
        #expect(await eventually { host.composeSlot.text == "message" })
        #expect(writes.all.isEmpty && host.composeSlot.draft.maybeTyped == nil)
        // After a loss the notice about that one stays.
        if since != .partArrived { #expect(Notice.shared.message == (since == .otherProgram ? Messages.otherProgram : Messages.paneChanged)) }
        undo()

        guard since != .offScreen else { return }
        writes.stamp.fenced = since == .fenceDown
        var answer: (@MainActor (Bool) -> Void)?
        host.confirmPaste = { answer = $1 }
        host.paste("one\ntwo")
        undo = happens(since, host, writes)
        answer?(true)
        #expect(writes.all.isEmpty && disk.asked == 1)
        #expect(Notice.shared.message == (since == .otherProgram ? Messages.otherProgram : Messages.paneChanged))
        undo()
    }

    /// The first message arrives in part while the second is being saved: the warning about the first
    /// stays, and both are kept.
    @Test func theWarningAboutAPartOutlivesTheNextMessage() async {
        let (host, writes, _, disk) = keptHost()
        defer { Notice.shared.dismiss() }
        type(host, "first")
        host.sendCompose()
        #expect(await eventually { disk.asked == 1 })
        disk.end()
        #expect(await eventually { writes.all.count == 1 })
        type(host, "second")
        host.sendCompose()
        #expect(await eventually { disk.asked == 2 })
        writes.stamp.losses += 1
        writes.end?(.partial)
        #expect(Notice.shared.message == Messages.messagePartly)
        disk.end()
        #expect(await eventually { !host.term.saving })
        #expect(await eventually { !host.composeSlot.unsent.isEmpty })
        #expect(writes.all.count == 1 && Notice.shared.message == Messages.messagePartly)
        #expect(host.composeSlot.text == "first" && host.composeSlot.draft.maybeTyped == true)
        #expect(host.composeSlot.unsent.map(\.text) == ["second"])
    }

    /// The question about the message itself, and the same turn's check as its writes leave.
    @Test func aMessageIsCheckedAgainAsEachWriteLeaves() {
        let (host, writes, _) = makeHost()
        defer { Notice.shared.dismiss() }
        var answer: (@MainActor (Bool) -> Void)?
        host.confirmPaste = { answer = $1 }
        type(host, "one\ntwo")
        host.sendCompose()
        writes.stamp.connection += 1
        answer?(true)
        #expect(writes.all.isEmpty && host.composeSlot.text == "one\ntwo" && Notice.shared.message == Messages.paneChanged)

        // The fence that was up holds it, and comes down over the same screen: it goes.
        writes.stamp.fenced = true
        host.sendCompose()
        answer?(true)
        #expect(writes.all.count == 1)
        writes.stamp.fenced = false
        #expect(writes.still?() == true)
        // Its text was answered; the connection was another before the Return.
        writes.stamp.connection += 1
        #expect(writes.still?() == false)
        writes.end?(.partial)
        #expect(host.composeSlot.draft.maybeTyped == true && Notice.shared.message == Messages.messagePartly)
    }

    /// Insert Path's question, and the one for files that were just sent: after the answer, and again as
    /// the write leaves, nothing goes to another screen, nor to a program that takes a path in another form.
    @Test func anInsertGoesOnlyToThePaneThePersonSaw() throws {
        let (host, writes, model) = try fileHost(program: "zsh")
        defer { withExtendedLifetime(model) {}; Notice.shared.dismiss() }
        let files = try #require(host.files), server = files.server
        server.capabilities.record(method: FileMethod.listDir.full, host: nil, .present, serial: server.capabilities.serial)
        var answer: (@MainActor (Bool) -> Void)?
        files.confirmInsert = { answer = $2 }
        let asks: [() -> Void] = [{ files.insert(path: "/tmp/a b", cwd: nil, home: "") }, { files.insertSent(["/tmp/a b"], done: "Sent a b") }]
        for ask in asks {
            server.meta["b"]?.foreground = "htop"
            answer = nil
            ask()
            writes.stamp.raises += 1
            // Not in one expression: that crashes the compiler.
            let confirm = try #require(answer)
            confirm(true)
            #expect(writes.all.isEmpty && Notice.shared.message == Messages.paneChanged)

            ask()
            server.meta["b"]?.foreground = "zsh"
            answer?(true)
            #expect(writes.all.isEmpty && Notice.shared.message == Messages.otherProgram)

            server.meta["b"]?.foreground = "htop"
            ask()
            answer?(true)
            #expect(writes.all.map(\.bytes) == [b("/tmp/a b ")] && writes.still?() == true)
            server.meta["b"]?.foreground = "zsh"
            #expect(writes.still?() == false)
            // It says so when nothing came of it, whoever dropped it.
            Notice.shared.dismiss()
            writes.end?(.refused)
            #expect(Notice.shared.message == Messages.otherProgram)
            writes.all = []
        }
    }

    /// A paste isn't kept anywhere, so its loss is always said.
    @Test func aConfirmedPasteThatDidNotGoSaysSo() {
        let (host, writes, _) = makeHost()
        defer { Notice.shared.dismiss() }
        host.confirmPaste = { $1(true) }
        for end in [TerminalStream.Delivery.unsent, .refused] {
            Notice.shared.dismiss()
            host.paste("one\ntwo")
            writes.end?(end)
            #expect(Notice.shared.message == Messages.nothingSent)
        }
    }

    /// Without a connection the text stays where it is.
    @Test func sendWithoutAConnectionIsRefusedAtOnce() {
        let (host, writes, _) = makeHost()
        defer { Notice.shared.dismiss() }
        writes.stamp.connected = false
        host.openCompose()
        type(host, "message")
        host.sendCompose()
        #expect(writes.all.isEmpty && host.composeSlot.open && host.keyBar.compose.field.text == "message")
        #expect(Notice.shared.message == Messages.stillReconnecting)
    }

    /// It couldn't be written: it isn't sent, and is the draft again.
    @Test func aMessageThatCantBeSavedIsNotSent() async {
        let (host, writes, _, disk) = keptHost()
        defer { Notice.shared.dismiss() }
        host.openCompose()
        type(host, "message")
        host.sendCompose()
        #expect(await eventually { disk.asked == 1 })
        disk.end(false)
        #expect(await eventually { host.composeSlot.text == "message" })
        #expect(writes.all.isEmpty && host.composeSlot.open && host.composeSlot.draft.maybeTyped == nil)
        #expect(Notice.shared.message == Messages.messageNotSaved && !host.term.takesNothing)
    }

    /// Several messages that never left stay several, and come back oldest first.
    @Test func messagesThatNeverLeftComeBackOneByOne() {
        let (host, writes, _) = makeHost()
        var ends: [(@MainActor (TerminalStream.Delivery) -> Void)?] = []
        for text in ["one", "two"] {
            type(host, text)
            host.sendCompose()
            ends.append(writes.end)
        }
        type(host, "new")
        for end in ends { end?(.unsent) }
        #expect(host.composeSlot.text == "new" && host.composeSlot.unsent.map(\.text) == ["one", "two"])
        for next in ["one", "two", ""] {
            host.sendCompose()
            #expect(host.composeSlot.text == next)
        }
        #expect(writes.all.map(\.bytes) == ["one", "two", "new", "one", "two"].map(b))
    }

    /// Neither the message nor what was typed since is lost or changed: the message waits until
    /// the field is free.
    @Test func aMessageThatNeverLeftWaitsBehindANewerDraft() {
        let (host, writes, _) = makeHost()
        type(host, "old")
        host.sendCompose()
        let end = writes.end
        type(host, "new")
        end?(.unsent)
        #expect(host.keyBar.compose.field.text == "new" && host.composeSlot.text == "new")
        host.sendCompose()
        #expect(writes.all.last?.bytes == b("new"), "sent alone")
        #expect(host.keyBar.compose.field.text == "old" && host.composeSlot.text == "old")
        #expect(writes.all.count == 2, "and it is never sent by itself")
    }

    /// The real stream drops it inside the write: a pane with no screen yet.
    @Test func aMessageDroppedInsideItsWriteIsThereAgain() {
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let host = TerminalHost(stream: TerminalStream(control: control, sessionID: "s", blockID: "b"), sizing: .mirror,
                                fontSize: 12, theme: ThemeStore.fallback)
        host.stream.start()
        defer { host.stream.stop() }
        #expect(host.stream.isFenced)
        // As a fence that goes up between the tap and the write.
        host.isCurrent = { true }
        host.inputStamp = { [stream = host.stream] in
            var stamp = stream.inputStamp
            stamp.connected = true
            return stamp
        }
        var fates: [TerminalStream.Delivery] = []
        let write = host.composeWrite
        host.composeWrite = { bytes, then, still, ended in
            write(bytes, then, still) {
                fates.append($0)
                ended($0)
            }
        }
        host.openCompose()
        type(host, "keep me")
        host.sendCompose()
        #expect(fates == [.unsent], "one write, which never left")
        #expect(host.composeSlot.text == "keep me" && host.keyBar.compose.field.text == "keep me")
        #expect(host.composeSlot.open)
    }

    // MARK: Files

    /// A host with the files of a pane whose program is `program`; its uploads land at once.
    private func fileHost(program: String) throws -> (TerminalHost, Writes, AppModel) {
        let prefs = Prefs(defaults: UserDefaults(suiteName: "ComposeTests-\(UUID().uuidString)")!)
        let model = AppModel(prefs: prefs, connect: false)
        let server = ServerConnection(config: ServerConfig(name: "studio", url: "http://127.0.0.1:1"), prefs: prefs,
                                      notifier: model.notifier, deviceID: "a1b2c3d4")
        let (host, writes, _) = makeHost(program == "claude" ? Self.bracketed : "", control: server.control)
        var meta = BlockMeta()
        meta.foreground = program
        server.meta["b"] = meta
        server.phase = .online
        server.synced = true
        let files = PaneFiles(server: server, sessionID: "s", blockID: "b")
        files.drafts.prepare = { file, _ in .ready(file) }
        files.drafts.expensive = { false }
        files.drafts.upload = { _, name, _, _ in "/tmp/pteron-1/" + name }
        host.files = files
        files.drafts.route = { .upload }
        return (host, writes, model)
    }

    private func addFile(_ name: String, to host: TerminalHost) throws {
        host.composeSlot.draft.files.append(try #require(DraftFile(FileStaging.stage(data: Data("x".utf8), as: name))))
    }

    private func ready(_ host: TerminalHost) async -> Bool {
        await eventually { host.keyBar.compose.capsule?.ready == true }
    }

    /// An upload's end sends nothing; Send then writes the paths under the text, and the files
    /// come back with a message that never left.
    @Test func uploadNeverSends() async throws {
        let (host, writes, model) = try fileHost(program: "claude")
        defer { withExtendedLifetime(model) {} }
        try addFile("a b.png", to: host)
        #expect(host.keyBar.hasDraft, "files alone are a draft")
        host.openCompose()
        #expect(host.keyBar.compose.capsule?.ready == false)
        host.sendCompose()
        #expect(writes.all.isEmpty, "not there yet")
        #expect(await ready(host))
        #expect(writes.all.isEmpty && host.composeSlot.open)
        type(host, "Look:")
        host.sendCompose()
        #expect(writes.all.count == 1)
        #expect(writes.all.last?.bytes == b("\u{1b}[200~Look:\n\n/tmp/pteron-1/a b.png\u{1b}[201~"))
        #expect(host.composeSlot.draft.isEmpty && host.keyBar.compose.capsule == nil)
        writes.end?(.unsent)
        #expect(host.composeSlot.draft.files.map(\.name) == ["a b.png"] && host.composeSlot.text == "Look:")
        #expect(host.keyBar.compose.capsule?.ready == true)
    }

    /// The paths are the pane's computer's: a program that runs elsewhere never gets them.
    @Test func filesNeverGoToAProgramOnAnotherComputer() async throws {
        let (host, writes, model) = try fileHost(program: "ssh")
        defer { withExtendedLifetime(model) {} }
        try addFile("a.png", to: host)
        host.openCompose()
        #expect(await ready(host))
        host.sendCompose()
        #expect(writes.all.isEmpty)
        #expect(host.composeSlot.draft.files.count == 1 && host.composeSlot.open)
    }

    /// Another program came to the front while the question was up: the answer wasn't about it.
    @Test func aProgramThatChangedDuringTheQuestionGetsNothing() async throws {
        let (host, writes, model) = try fileHost(program: "zsh")
        defer { withExtendedLifetime(model) {} }
        try addFile("a b.png", to: host)
        host.openCompose()
        #expect(await ready(host))
        type(host, "echo")
        var answer: (@MainActor (Bool) -> Void)?
        host.confirmPaste = { answer = $1 }
        for (program, sent) in [("ssh", 0), ("vim", 0), ("zsh", 1)] {
            host.files?.server.meta["b"]?.foreground = "zsh"
            host.sendCompose()
            host.files?.server.meta["b"]?.foreground = program
            answer?(true)
            #expect(writes.all.count == sent, "\(program)")
            #expect(host.composeSlot.draft.files.count == 1 - sent)
        }
        #expect(writes.all.last?.bytes == b("echo\r\r/tmp/pteron-1/a\\ b.png"))
        Notice.shared.dismiss()
    }

    /// The message waits behind other input: as its turn comes, the very program that was in front
    /// at the tap has to be there still, by the newest word of it. Both agents here take the same
    /// text in the same way.
    @Test func aWaitingMessageGoesToNoOtherProgram() async throws {
        let (host, writes, model) = try fileHost(program: "claude")
        defer { withExtendedLifetime(model) {}; Notice.shared.dismiss() }
        let server = try #require(host.files?.server)
        var seen = BlockMeta()
        seen.foreground = "claude"
        seen.foregroundPID = 1
        var codex = seen, again = seen, gone = seen
        codex.foreground = "codex"
        again.foregroundPID = 2
        gone.exited = true
        try addFile("a.png", to: host)
        for withFile in [true, false] {
            if !withFile { host.composeSlot.draft.files = [] }
            for other in [codex, again, gone] {
                server.pendingMeta = [:]
                server.meta["b"] = seen
                if !host.composeSlot.open { host.openCompose() }
                #expect(withFile ? await ready(host) : true)
                type(host, "look")
                Notice.shared.dismiss()
                host.sendCompose()
                #expect(writes.still?() == true, "nothing changed")
                // Heard, and not on screen yet.
                server.pendingMeta["b"] = other
                #expect(writes.still?() == false)
                writes.end?(.unsent)
                #expect(host.composeSlot.text == "look" && host.composeSlot.draft.files.count == (withFile ? 1 : 0))
                #expect(host.composeSlot.open && Notice.shared.message == Messages.otherProgram)
            }
        }
        // Changed before the tap, and the screen hadn't said so.
        let sent = writes.all.count
        host.sendCompose()
        #expect(writes.all.count == sent && host.composeSlot.text == "look")
    }

    /// Paths go only where the program in front is known now; text goes over an exact screen.
    @Test func filesWaitForTheComputerToBeReadAgain() async throws {
        let (host, writes, model) = try fileHost(program: "claude")
        defer { withExtendedLifetime(model) {}; Notice.shared.dismiss() }
        try addFile("a.png", to: host)
        host.openCompose()
        #expect(await ready(host))
        host.files?.server.synced = false
        host.sendCompose()
        #expect(writes.all.isEmpty && host.composeSlot.draft.files.count == 1)
        #expect(Notice.shared.message == Messages.stillReconnecting)
        host.composeSlot.draft.files = []
        type(host, "text")
        host.sendCompose()
        #expect(writes.all.count == 1 && writes.still?() == true)
    }

    @Test func theCapsuleSitsBetweenAttachAndSend() {
        let card = ComposeCard()
        card.attachAvailable = true
        #expect(card.accessibilityElements?.count == 4)
        card.capsule = DraftCapsule(title: "shot.png · 40%", tap: nil, ready: false, files: [.init(id: UUID(), name: "shot.png")])
        card.show(text: "text")
        for (compact, width) in [(false, 360.0), (true, 360.0), (false, 240.0)] {
            card.fit(compact: compact, category: .large)
            card.frame = CGRect(x: 0, y: 0, width: width, height: ComposeCard.height(compact: compact))
            card.layoutIfNeeded()
            let shown = card.subviews.compactMap { $0 as? UIButton }.filter { !$0.isHidden }
            #expect(shown.count == (compact ? 3 : 4))
            let send = shown.first { $0.accessibilityLabel == "Send" }!, attach = shown.first { $0.accessibilityLabel == "Attach" }!
            let files = shown.first { $0.accessibilityLabel == "shot.png · 40%" }!
            #expect(files.frame.minX > attach.frame.maxX && files.frame.maxX < send.frame.minX && files.frame.width > 40)
            #expect(!send.isEnabled, "text alone doesn't make it ready")
        }
    }

    // MARK: Recent Messages

    private nonisolated static func front(_ pid: Int) -> FrontAgent {
        var meta = BlockMeta()
        meta.foreground = "claude"
        meta.foregroundPID = pid
        return FrontAgent(program: FrontProgram(meta), record: nil, records: [], doubt: 0)
    }

    private func messages(agent: @escaping @MainActor () -> FrontAgent? = { ComposeTests.front(1) },
                          isStill: @escaping @MainActor (FrontAgent) async -> Bool = { _ in true },
                          sent: @escaping @MainActor (String) -> Void = { _ in }) -> PaneMessages {
        PaneMessages(list: RecentMessages(), agent: agent, isStill: isStill, sent: sent, add: { _ in })
    }

    /// Lets the work a delivery started run to its end: here none of it waits for anything.
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    /// Only what arrived whole at an agent is listed, as it was typed, and only then the server is
    /// asked, once.
    @Test func onlyAMessageThatArrivedAtAnAgentIsListed() async {
        defer { Notice.shared.dismiss() }
        for (setup, agent, end, listed) in [
            (Self.bracketed, true, TerminalStream.Delivery.delivered, true),
            (Self.bracketed, true, .unsent, false), (Self.bracketed, true, .refused, false),
            (Self.bracketed, true, .partial, false), (Self.bracketed, true, .unknown, false),
            (Self.bracketed, false, .delivered, false),
            // A password prompt never asks for bracketed paste, whatever the pane is said to hold.
            ("", true, .delivered, false),
        ] {
            let (host, writes, _) = makeHost(setup)
            var sent: [String] = [], reads = 0
            host.messages = messages(agent: { agent ? Self.front(1) : nil }, isStill: { _ in reads += 1; return true }, sent: { sent.append($0) })
            type(host, "  fix it\n")
            host.confirmPaste = { _, answer in answer(true) }
            host.sendCompose()
            #expect(writes.still?() == true)
            await settle()
            #expect(sent.isEmpty && reads == 0, "not before it arrived")
            writes.end?(end)
            await settle()
            #expect(sent == (listed ? ["  fix it\n"] : []) && reads == (listed ? 1 : 0), "\(agent) \(end)")
        }
    }

    /// A prompt that didn't ask for bracketed paste at Send may be one for a password, also when
    /// the program asks for it again before the message leaves. And the server has the last word.
    @Test(arguments: [("", true, false), (bracketed, false, false), (bracketed, true, true)])
    func aMessageThatMayBeAPasswordIsNotListed(_ atSend: String, _ still: Bool, _ listed: Bool) async {
        let (host, writes, _) = makeHost(atSend)
        var sent: [String] = []
        host.messages = messages(isStill: { _ in still }, sent: { sent.append($0) })
        type(host, "secret")
        host.sendCompose()
        host.term.feed(text: Self.bracketed)
        host.term.core.sync()
        #expect(writes.still?() == true, "it is sent all the same")
        writes.end?(.delivered)
        await settle()
        #expect(sent == (listed ? ["secret"] : []))
    }

    /// The agent in front, which a test changes under a message on its way.
    @MainActor private final class Front { var pid: Int? }

    /// The same agent has to be there at Send and at every write, a write tried again among them.
    /// Nil is an agent that waits for a sign-in, or one that isn't known now.
    @Test(arguments: [([nil, 1, 1], false), ([1, nil, 1], false), ([1, 1, nil], false), ([1, 2, 2], false), ([1, 1, 2], false), ([1, 1, 1], true)] as [([Int?], Bool)])
    func aMessageOnceExcludedStaysExcluded(_ seen: [Int?], _ listed: Bool) async {
        let (host, writes, _) = makeHost(Self.bracketed)
        let front = Front()
        var sent: [String] = []
        front.pid = seen[0]
        host.messages = messages(agent: { front.pid.map(Self.front) }, sent: { sent.append($0) })
        type(host, "secret")
        host.sendCompose()
        front.pid = seen[1]
        #expect(writes.still?() == true, "it is sent all the same")
        // Asked for its Return.
        front.pid = seen[2]
        #expect(writes.still?() == true)
        front.pid = 1
        writes.end?(.delivered)
        await settle()
        #expect(sent == (listed ? ["secret"] : []))
    }

    /// + has two reasons to show, and neither takes the other's away.
    @Test func attachShowsForFilesOrForMessages() throws {
        let (host, _, _) = makeHost()
        let card = host.keyBar.compose
        let button = try #require(card.subviews.compactMap { $0 as? UIButton }.first { $0.accessibilityLabel == "Attach" })
        let shown = messages()
        host.messages = shown
        #expect(button.isHidden && host.composeMenu().children.isEmpty, "nothing to show")
        host.openCompose()
        shown.list.change { $0.add("again", server: UUID(), now: Date()) }
        #expect(!button.isHidden && host.composeMenu().children.count == 1)
        host.refreshFiles()
        #expect(!button.isHidden, "the pane takes no files")
        #expect(!host.keyBar.attachAvailable, "and the key bar has no attach key")
        shown.list.change { $0.clearRecent() }
        #expect(button.isHidden)
        host.keyBar.attachAvailable = true
        #expect(!button.isHidden)
        host.showDraft()
        #expect(!button.isHidden)
    }

    /// What happens while the list is up, or to it.
    enum Meanwhile: CaseIterable { case nothing, paneSwitch, tabMoved, paneClosed, notPicked }

    /// The list as + opens it and a tap on a row of it: the message goes behind what is being
    /// written in the pane whose + was tapped, once the list is gone, and nothing is sent.
    @Test(arguments: Meanwhile.allCases) func aPickedMessageGoesToItsPaneAndIsNotSent(_ meanwhile: Meanwhile) async throws {
        defer { Notice.shared.dismiss() }
        Notice.shared.dismiss()
        let name = "ComposeTests-\(UUID().uuidString)", d = try #require(UserDefaults(suiteName: name))
        d.removePersistentDomain(forName: name)
        let model = AppModel(prefs: Prefs(defaults: d), connect: false)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: model.prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        func view(_ session: String, _ blocks: [String]) -> SessionView {
            let tiled: JSONObject = ["kind": "tiled", "blocks": blocks.map { ["block_id": $0, "creator_name": "com.superlogical.terminal"] as JSONObject }]
            return SessionView(["revision": 1, "session_id": session, "active_window_id": "w\(session)",
                                "windows": [["window_id": "w\(session)", "layers": [tiled]] as JSONObject]])
        }
        model.servers = [server]
        server.sessions = [SessionEntry(id: "s1", label: "s1"), SessionEntry(id: "s2", label: "s2")]
        server.views = ["s1": view("s1", ["b1", "b2"]), "s2": view("s2", ["b3"])]
        server.phase = .online
        server.synced = true
        let pool = TerminalHostPool(composeSlots: model.compose.slots)
        model.compose.pool = pool
        func key(_ session: String, _ block: String) -> TerminalHostPool.Key { .init(server: server.id, session: session, block: block) }
        func text(_ session: String, _ block: String) -> String { model.compose.slots.slot(for: key(session, block)).text }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 800))
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first { window.windowScene = scene }
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let (host, writes, _) = makeHost(Self.bracketed), (other, otherWrites, _) = makeHost(Self.bracketed)
        for (h, block) in [(host, "b1"), (other, "b2")] {
            h.composeSlot = model.compose.slots.slot(for: key("s1", block))
            pool.add(h, for: key("s1", block))
            h.frame = root.view.bounds
            root.view.addSubview(h)
        }
        host.isActive = true
        host.messages = PaneMessages(model: model, server: server, sessionID: "s1", blockID: "b1")
        type(host, "half a thought")
        type(other, "another")
        model.messages.change { $0.add("  one\ntwo", server: server.id, now: Date()) }

        let row = try #require(host.composeMenu().children.last as? UIMenu).children.first as? UIAction
        #expect(row?.title == "Recent Messages…")
        host.showRecentMessages()
        let screen = try #require(root.presentedViewController as? RecentMessagesScreen)
        #expect(await eventually { screen.viewIfLoaded?.window != nil && !screen.isBeingPresented })
        let list = screen.rootView
        switch meanwhile {
        case .nothing, .notPicked: break
        case .paneSwitch:
            host.isActive = false
            other.isActive = true
        case .tabMoved: server.views = ["s1": view("s1", ["b2"]), "s2": view("s2", ["b3", "b1"])]
        case .paneClosed: server.views["s1"] = view("s1", ["b2"])
        }
        if meanwhile == .notPicked { list.done() } else { list.pick(try #require(list.messages.log.recent.first).text) }
        #expect(text("s1", "b1") == "half a thought", "not while the list is up")
        #expect(await eventually { root.presentedViewController == nil && screen.onGone == nil })

        let added = "half a thought\n\n  one\ntwo"
        switch meanwhile {
        case .nothing, .paneSwitch:
            #expect(text("s1", "b1") == added && host.keyBar.compose.field.text == added)
        case .tabMoved:
            #expect(text("s2", "b1") == added && host.keyBar.compose.field.text == added, "where its tab is now")
            #expect(model.compose.slots.slot(for: key("s2", "b1")) === host.composeSlot, "the draft it had goes along")
        case .paneClosed:
            #expect(text("s1", "b1") == "half a thought" && Notice.shared.message == Messages.paneClosed)
        case .notPicked:
            #expect(text("s1", "b1") == "half a thought")
        }
        #expect(text("s1", "b2") == "another")
        #expect(writes.all.isEmpty && otherWrites.all.isEmpty)
    }

    // MARK: Adding to a draft

    @Test func anItemIsAddedAtTheEndInPlaceAndOnce() {
        let (host, writes, _) = makeHost()
        let intake = ComposeIntake(), pool = TerminalHostPool(composeSlots: intake.slots)
        intake.pool = pool
        let key = TerminalHostPool.Key(server: UUID(), session: "s", block: "b")
        host.composeSlot = intake.slots.slot(for: key)
        pool.add(host, for: key)
        type(host, "my words")
        host.keyBar.compose.field.selectedRange = NSRange(location: 2, length: 0)
        let item = DraftItem(pieces: [.quote("a\nb")])
        intake.add(item, to: key, show: .quietly)
        let text = "my words\n\n> a\n> b\n\n"
        #expect(host.keyBar.compose.field.text == text && host.composeSlot.text == text)
        #expect(host.keyBar.compose.field.selectedRange == NSRange(location: (text as NSString).length, length: 0))
        #expect(!host.composeSlot.open)
        intake.add(item, to: key, show: .open)
        #expect(host.composeSlot.text == text, "the same item only once")
        #expect(host.composeSlot.open && host.keyBar.composeOpen)
        #expect(writes.all.isEmpty)
    }

    /// The page's address, a blank line and the cursor's line all show, whether Compose opens with
    /// them or is open already. Typing then changes no height, and a long quote stops at a limit.
    @Test func theCardTakesTheHeightAnAddedTextNeeds() {
        for open in [false, true] {
            let (host, _, _) = makeHost()
            let bar = host.keyBar, card = bar.compose, field = card.field
            func layOut() {
                bar.frame = CGRect(x: 0, y: 0, width: 390, height: bar.intrinsicContentSize.height)
                bar.setNeedsLayout()
                bar.layoutIfNeeded()
                card.layoutIfNeeded()
            }
            layOut()
            if open { host.openCompose() }
            layOut()
            host.composeAppend("http://localhost:3000/a\n\n")
            if !open { host.openCompose() }
            layOut()
            let line = field.font?.lineHeight ?? 0
            #expect(field.bounds.height >= 3 * line + 16, "all three lines, open before: \(open)")
            #expect(field.contentOffset.y == 0)
            #expect(bar.intrinsicContentSize.height == KeyBar.barHeight + card.bounds.height + KeyBar.cardGap)
            let fitted = card.bounds.height
            type(host, field.text + "1\n2\n3\n4\n5")
            layOut()
            #expect(card.bounds.height == fitted, "typing resizes nothing")
            host.composeAppend("\n\n" + String(repeating: "> a line\n", count: 400))
            layOut()
            #expect(card.bounds.height > fitted && card.bounds.height <= ComposeCard.height(compact: false) + ComposeCard.growth)
            host.closeCompose()
            #expect(bar.intrinsicContentSize.height == KeyBar.barHeight)
        }
    }

    @Test func anItemKeepsWhatAnInputMethodComposes() {
        let (host, _, _) = makeHost()
        let field = host.keyBar.compose.field
        type(host, "abc ")
        field.selectedRange = NSRange(location: 4, length: 0)
        field.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0))
        host.composeAppend("\n\n> q\n\n")
        #expect(field.markedTextRange == nil)
        #expect(field.text == "abc にほ\n\n> q\n\n" && host.composeSlot.text == field.text)
    }

    /// No terminal for the pane yet: the draft is there, open, and its keyboard is owed.
    @Test func anItemForAPaneNotOnScreenOpensComposeWhenItIs() {
        let intake = ComposeIntake(), pool = TerminalHostPool(composeSlots: intake.slots)
        intake.pool = pool
        let panes = WindowPanes()
        intake.owe = { panes.owe($0, quiet: false) }
        let key = TerminalHostPool.Key(server: UUID(), session: "s", block: "b")
        intake.add(DraftItem(pieces: [.text("look")]), to: key, show: .open)
        #expect(intake.slots.slot(for: key).open)
        #expect(panes.takeOwed(key) == false, "the keyboard, shown")
        let (host, _, _) = makeHost()
        host.composeSlot = intake.slots.slot(for: key)
        #expect(host.keyBar.composeOpen && host.keyBar.compose.field.text == "look")
    }

    /// A pane has one slot, whichever session its tab is in: asked for under another session, or
    /// told that the tab moved, it is the same one.
    @Test func aMovedTabTakesItsDraftAlong() {
        let slots = ComposeSlots(), server = UUID()
        let a = TerminalHostPool.Key(server: server, session: "a", block: "b")
        let c = TerminalHostPool.Key(server: server, session: "c", block: "b")
        let slot = slots.slot(for: a)
        slot.text = "one"
        #expect(slots.slot(for: c) === slot && slots.count == 1)
        slots.rekey(c, to: a)
        #expect(slots.slot(for: a) === slot && slots.count == 1 && slot.text == "one")
        // The same pane id on another computer is another pane.
        #expect(slots.slot(for: .init(server: UUID(), session: "a", block: "b")).text.isEmpty)
    }

    @Test func eachPaneKeepsItsDraftAndWhetherComposeIsOpen() {
        let slots = ComposeSlots()
        let a = TerminalHostPool.Key(server: UUID(), session: "s", block: "a")
        let other = TerminalHostPool.Key(server: a.server, session: "s", block: "b")
        let (first, _, _) = makeHost()
        first.composeSlot = slots.slot(for: a)
        first.openCompose()
        type(first, "half a thought")
        // The host goes (parked, evicted); a new one for the same pane shows the draft, open.
        let (again, _, _) = makeHost()
        again.composeSlot = slots.slot(for: a)
        #expect(again.keyBar.composeOpen)
        #expect(again.keyBar.compose.field.text == "half a thought")
        // Another pane has its own.
        let (next, _, _) = makeHost()
        next.composeSlot = slots.slot(for: other)
        #expect(!next.keyBar.composeOpen)
        #expect(next.keyBar.compose.field.text.isEmpty)
        // A pane whose session closed lets its draft go.
        slots.keep(servers: [a.server]) { _ in .init(sessions: ["another"], whole: true) { _ in nil } }
        #expect(slots.count == 0 && slots.slot(for: a).text.isEmpty)
    }

    /// Compose's text follows the text size; at the default size and below, the card is the one
    /// it always was.
    @Test func theCardGrowsOnlyForLargeText() {
        let usual = ComposeCard.font(compact: false, category: .large)
        #expect(usual.pointSize == 17 && usual.lineHeight == UIFont.systemFont(ofSize: 17).lineHeight)
        for category in [UIContentSizeCategory.extraSmall, .medium, .large] {
            #expect(ComposeCard.height(compact: false, category: category) == 112)
            #expect(ComposeCard.height(compact: true, category: category) == 52)
        }
        for compact in [false, true] {
            var last = ComposeCard.height(compact: compact)
            for category in [UIContentSizeCategory.extraExtraExtraLarge, .accessibilityLarge, .accessibilityExtraExtraExtraLarge] {
                let height = ComposeCard.height(compact: compact, category: category)
                #expect(height >= last)
                last = height
                let card = ComposeCard()
                card.fit(compact: compact, category: category)
                card.frame = CGRect(x: 0, y: 0, width: 390, height: height)
                card.layoutIfNeeded()
                let line = card.field.font?.lineHeight ?? 0
                #expect(card.field.bounds.height >= line + 16, "a whole line shows at \(category.rawValue)")
                // Also under the line over a reply that may be in the pane already.
                card.maybeTyped = true
                card.layoutIfNeeded()
                let note = card.subviews.compactMap { $0 as? UILabel }.first { $0.text == Messages.maybeInPane }
                #expect(note?.isHidden == false && note?.frame.maxY == card.field.frame.minY)
                #expect(card.field.bounds.height >= line + card.field.textContainerInset.top, "\(category.rawValue)")
            }
        }
        #expect(ComposeCard.height(compact: false, category: .accessibilityExtraExtraExtraLarge) < 170)
        #expect(ComposeCard.height(compact: true, category: .accessibilityExtraExtraExtraLarge) < 66)
    }

    @Test func composeOpensAndClosesWithItsKeyAndMakesTheBarTallerOnce() {
        let (host, _, _) = makeHost()
        #expect(!host.keyBar.composeOpen)
        host.keyBar.fire("compose")
        #expect(host.composeSlot.open && host.keyBar.composeOpen)
        #expect(!host.keyBar.compose.isHidden)
        #expect(KeyBar.height(compact: false, composeOpen: true) == KeyBar.barHeight + ComposeCard.height(compact: false) + KeyBar.cardGap)
        #expect(KeyBar.height(compact: true, composeOpen: true) == KeyBar.compactBarHeight + ComposeCard.height(compact: true) + KeyBar.cardGap)
        let compose = host.keyBar.allCaps.first { $0.key == "compose" }
        #expect(compose?.accessibilityValue == "Open")
        host.keyBar.fire("compose")
        #expect(!host.composeSlot.open && !host.keyBar.composeOpen)
        #expect(host.keyBar.compose.isHidden)
        #expect(compose?.accessibilityValue == nil)
    }

    @Test func aKeyTypedWithTheBarsCtrlGoesToThePaneNotTheMessage() {
        let (host, _, spy) = makeHost()
        let card = host.keyBar.compose
        #expect(card.takesModifiedKey?("c") == false, "no modifier: the field types it")
        host.keyBar.fire("ctrl")
        #expect(card.takesModifiedKey?("c") == true)
        #expect(spy.sent.last == [0x03])
        #expect(host.keyBar.ctrl == .off, "the one-shot ctrl is used up")
    }

    @Test func theCardsButtonsSpeak() {
        let (host, _, _) = makeHost()
        host.refreshFiles()
        let card = host.keyBar.compose
        let labels = (card.accessibilityElements as? [NSObject])?.compactMap(\.accessibilityLabel) ?? []
        #expect(labels == ["Close Compose", ComposePlaceholder.plain, "Attach", "Send"])
    }

    @Test func barKeysThatTypeText() {
        for key in ["~", "|", "..", "1", ":", "x"] { #expect(KeyBar.composeText(for: key) == key, "\(key)") }
        for key in ["esc", "tab", "shift-tab", "enter", "ctrl-c", "f1", "up", "backspace", "paste", "ctrl", "shift"] {
            #expect(KeyBar.composeText(for: key) == nil, "\(key)")
        }
    }
}

/// What compose's empty field says.
struct ComposePlaceholderTests {
    @Test func theAgentOrTheProgramAndTheFolder() {
        #expect(ComposePlaceholder.text(agent: .claude, program: "node", pwd: "/Users/abe/pteron") == "Message Claude Code ~/pteron")
        #expect(ComposePlaceholder.text(agent: .codex, program: nil, pwd: "/home/abe/src/app") == "Message Codex ~/src/app")
        #expect(ComposePlaceholder.text(agent: nil, program: "zsh", pwd: "/Users/abe") == "Message zsh ~")
        #expect(ComposePlaceholder.text(agent: nil, program: "vim", pwd: "/etc") == "Message vim /etc")
        #expect(ComposePlaceholder.text(agent: nil, program: " ", pwd: nil) == "Message")
        #expect(ComposePlaceholder.text(agent: nil, program: nil, pwd: nil) == "Message")
        #expect(ComposePlaceholder.folder("file:///Users/abe/x/") == "~/x")
    }
}

/// The handle's drag: when it begins and when letting go closes compose.
struct ComposeDragTests {
    private let handle = CGRect(x: 0, y: 0, width: 390, height: ComposeDrag.handleHeight)
    private let start = CGPoint(x: 195, y: 10)

    private func begins(to dx: CGFloat, _ dy: CGFloat, velocity: CGPoint = .zero, from start: CGPoint? = nil,
                        buttons: [CGRect] = []) -> Bool {
        let s = start ?? self.start
        return ComposeDrag.begins(from: s, to: CGPoint(x: s.x + dx, y: s.y + dy), velocity: velocity, handle: handle, buttons: buttons)
    }

    @Test func aSlowDragDownBegins() {
        // UIKit begins a pan about 10 pt from the touch; a slow drag has almost no velocity.
        #expect(begins(to: 0, 10))
        #expect(begins(to: 3, 10, velocity: .zero))
        #expect(begins(to: -4, 11, velocity: CGPoint(x: 0, y: 2)))
        // Into the field below the handle: it started in the handle.
        #expect(begins(to: 0, 40))
    }

    @Test func sidewaysOrUpDoesNotBegin() {
        #expect(!begins(to: 10, 0))
        #expect(!begins(to: -10, 3))
        #expect(!begins(to: 10, 9, velocity: CGPoint(x: 0, y: 900)), "more sideways: the velocity doesn't overrule it")
        #expect(!begins(to: 0, -10))
        #expect(!begins(to: 2, -10, velocity: CGPoint(x: 0, y: 300)))
    }

    @Test func theVelocityOnlyBreaksATie() {
        #expect(begins(to: 0, 0, velocity: CGPoint(x: 0, y: 40)))
        #expect(!begins(to: 0, 0, velocity: CGPoint(x: 40, y: 0)))
        #expect(!begins(to: 0, 0, velocity: .zero))
        #expect(begins(to: 7, 7, velocity: CGPoint(x: 1, y: 30)))
        #expect(!begins(to: 7, 7, velocity: CGPoint(x: 30, y: 1)))
    }

    @Test func startingInTheFieldOrOnAButtonDoesNotBegin() {
        #expect(!begins(to: 0, 10, from: CGPoint(x: 195, y: 50)), "in the field, below the handle")
        #expect(!begins(to: 0, 10, from: CGPoint(x: 195, y: -2)))
        let send = CGRect(x: 346, y: 8, width: 36, height: 36)
        #expect(!begins(to: 0, 10, from: CGPoint(x: 360, y: 20), buttons: [send]))
        #expect(begins(to: 0, 10, from: CGPoint(x: 300, y: 20), buttons: [send]))
    }

    @Test func lettingGoClosesPastTheDistanceOrOnAFlick() {
        #expect(ComposeDrag.closes(drop: 40, speed: 0))
        #expect(ComposeDrag.closes(drop: 6, speed: 900))
        #expect(!ComposeDrag.closes(drop: 14, speed: 40))
        #expect(!ComposeDrag.closes(drop: 0, speed: 0))
    }
}

/// A pan whose touches are scripted: where the finger is, and how fast.
private final class ScriptedPan: UIPanGestureRecognizer {
    var at = CGPoint.zero
    var startAt = CGPoint.zero
    var speed = CGPoint.zero
    var scripted: UIGestureRecognizer.State = .possible
    override var state: UIGestureRecognizer.State {
        get { scripted }
        set { scripted = newValue }
    }
    override func location(in view: UIView?) -> CGPoint { at }
    override func translation(in view: UIView?) -> CGPoint { CGPoint(x: at.x - startAt.x, y: at.y - startAt.y) }
    override func velocity(in view: UIView?) -> CGPoint { speed }
}

/// The handle on a card laid out as on screen, driven by a scripted finger through the card's
/// own recognizer methods and into the host, as a drag on the phone is.
@MainActor
struct ComposeHandleTests {
    private func openHost(compact: Bool = false) -> (TerminalHost, ComposeCard) {
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let host = TerminalHost(stream: TerminalStream(control: control, sessionID: "s", blockID: "b"), sizing: .mirror,
                                fontSize: 12, theme: ThemeStore.fallback)
        host.composeWrite = { _, _, _, _ in }
        host.openCompose()
        let card = host.keyBar.compose
        card.fit(compact: compact, category: .large)
        card.frame = CGRect(x: 0, y: 0, width: 390, height: ComposeCard.height(compact: compact))
        card.layoutIfNeeded()
        return (host, card)
    }

    /// A drag from `from` down by `drop` in `steps` moves, then let go at `release` points a second.
    /// False when the card's recognizer didn't begin.
    private func drag(_ card: ComposeCard, from: CGPoint, drop: CGFloat, steps: Int = 8, speed: CGFloat,
                      release: CGFloat, during: (CGFloat) -> Void = { _ in }) -> Bool {
        let pan = ScriptedPan()
        card.addGestureRecognizer(pan)
        defer { card.removeGestureRecognizer(pan) }
        pan.startAt = from
        // UIKit asks about 10 pt in.
        pan.at = CGPoint(x: from.x, y: from.y + min(10, drop))
        pan.speed = CGPoint(x: 0, y: speed)
        guard card.gestureRecognizerShouldBegin(pan) else { return false }
        pan.scripted = .began
        card.panned(pan)
        for i in 1...steps {
            pan.at = CGPoint(x: from.x, y: from.y + drop * CGFloat(i) / CGFloat(steps))
            pan.scripted = .changed
            card.panned(pan)
            during(pan.at.y - from.y)
        }
        pan.speed = CGPoint(x: 0, y: release)
        pan.scripted = .ended
        card.panned(pan)
        return true
    }

    @Test func aSlowDragDownTheHandleClosesComposeAsItsKeyDoes() {
        let (host, card) = openHost()
        card.show(text: "draft")
        host.composeSlot.text = "draft"
        let follows = !UIAccessibility.isReduceMotionEnabled
        var moved: [CGFloat] = []
        let began = drag(card, from: CGPoint(x: 195, y: 10), drop: 60, speed: 40, release: 30) { _ in moved.append(card.transform.ty) }
        #expect(began, "a slow drag begins")
        if follows { #expect(moved.last == 60, "the card follows the finger") } else { #expect(moved.allSatisfy { $0 == 0 }) }
        #expect(!host.composeSlot.open && !host.keyBar.composeOpen && !host.term.composeOpen, "closed")
        #expect(card.transform == .identity)
        #expect(host.composeSlot.text == "draft" && card.field.text == "draft", "the draft stays")
    }

    @Test func aShortDragSettlesBack() {
        let (host, card) = openHost()
        #expect(drag(card, from: CGPoint(x: 195, y: 10), drop: 14, speed: 40, release: 20))
        #expect(host.composeSlot.open && host.keyBar.composeOpen, "still open")
    }

    @Test func aFlickClosesIt() {
        let (host, card) = openHost()
        #expect(drag(card, from: CGPoint(x: 195, y: 6), drop: 20, steps: 2, speed: 1_400, release: 1_500))
        #expect(!host.composeSlot.open)
    }

    @Test func aDragInTheFieldIsTheFields() {
        let (host, card) = openHost()
        let inField = CGPoint(x: card.field.frame.midX, y: card.field.frame.midY)
        #expect(inField.y > ComposeDrag.handleHeight)
        #expect(!drag(card, from: inField, drop: 60, speed: 40, release: 30))
        #expect(host.composeSlot.open)
    }

    @Test func theHandleIsAThumbTallAcrossTheTopOfEitherCard() {
        for compact in [false, true] {
            let (host, card) = openHost(compact: compact)
            #expect(card.handleArea == CGRect(x: 0, y: 0, width: 390, height: 30), "compact \(compact)")
            #expect(drag(card, from: CGPoint(x: 120, y: 26), drop: 50, speed: 50, release: 10), "compact \(compact)")
            #expect(!host.composeSlot.open, "compact \(compact)")
        }
    }
}
