import Testing
import UIKit
import RexKit
@testable import Pteron

/// Reply in the edit menu: from the selection to the pane's draft (docs/selection.md).
@MainActor
struct QuoteReplyTests {
    private func makeHost(_ text: String, agent: AgentKind? = .claude) -> TerminalHost {
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let host = TerminalHost(stream: TerminalStream(control: control, sessionID: "s", blockID: "b"), sizing: .mirror,
                                fontSize: 12, theme: ThemeStore.fallback)
        host.composeContext = { (agent: agent, program: nil, pwd: nil) }
        host.term.feed(text: text)
        host.term.core.sync()
        host.term.selectAllText()
        return host
    }

    private func titles(_ host: TerminalHost) -> [String] {
        host.editMenuInteraction(UIEditMenuInteraction(delegate: nil),
                                 menuFor: UIEditMenuConfiguration(identifier: nil, sourcePoint: .zero), suggestedActions: [])?
            .children.compactMap { ($0 as? UIAction)?.title } ?? []
    }

    @Test func onlyAnAgentsPaneOffersReplyRightAfterCopy() {
        let host = makeHost("hello")
        host.onQuote = { _ in }
        #expect(titles(host).prefix(2) == ["Copy", "Reply"])
        host.term.clearSelectedRange()
        #expect(!titles(host).contains("Reply"))
        let shell = makeHost("hello", agent: nil)
        shell.onQuote = { _ in }
        #expect(!titles(shell).contains("Reply"))
    }

    /// The text as it is at the tap, under what the draft has; the pane takes the focus, and
    /// compose is open whether or not the keyboard was up.
    @Test func replyAddsAQuoteAndOpensCompose() async {
        let host = makeHost("⏺ Drop the column?\r\n  It is old.")
        let intake = ComposeIntake(), pool = TerminalHostPool(composeSlots: intake.slots)
        intake.pool = pool
        let panes = WindowPanes()
        intake.owe = { panes.owe($0, quiet: false) }
        let key = TerminalHostPool.Key(server: UUID(), session: "s", block: "b")
        host.composeSlot = intake.slots.slot(for: key)
        pool.add(host, for: key)
        host.onQuote = { [weak host] text in
            guard let host, let key = pool.key(of: host) else { return }
            intake.add(DraftItem(pieces: [.quote(text)]), to: key, show: .open)
        }
        var focused = 0
        host.onFocus = { focused += 1 }
        host.composeSlot.text = "First:"
        await host.quoteSelection().value
        #expect(host.composeSlot.text == "First:\n\n> Drop the column?\n> It is old.\n\n")
        #expect(host.keyBar.compose.field.text == host.composeSlot.text)
        #expect(host.composeSlot.open && host.keyBar.composeOpen)
        #expect(focused == 1)
        #expect(!host.term.hasActiveSelection)
        #expect(panes.takeOwed(key) == false, "not on screen here: the keyboard comes with the pane")
    }

    @Test func nothingToQuoteKeepsTheSelection() async {
        let host = makeHost("──────────")
        var quotes: [String] = []
        host.onQuote = { quotes.append($0) }
        await host.quoteSelection().value
        #expect(quotes.isEmpty && host.term.hasActiveSelection)
    }

    @Test func tooMuchToQuoteKeepsTheSelection() async {
        let host = makeHost(String(repeating: "0123456789012345678901234567890123456789\r\n", count: 2_000))
        var quotes: [String] = []
        host.onQuote = { quotes.append($0) }
        await host.quoteSelection().value
        #expect(quotes.isEmpty && host.term.hasActiveSelection)
        #expect(Notice.shared.message == "That's too much to quote. Select less.")
    }

    /// The text is read off the main thread: a selection that changed meanwhile is not what the
    /// person tapped Reply on. Output that comes meanwhile changes nothing.
    @Test func onlyTheSelectionAtTheTapIsQuoted() async {
        let host = makeHost("one")
        var quotes: [String] = []
        host.onQuote = { quotes.append($0) }
        var reply = host.quoteSelection()
        host.term.clearSelectedRange()
        host.term.selectAllText()
        await reply.value
        #expect(quotes.isEmpty && host.term.hasActiveSelection)
        reply = host.quoteSelection()
        host.term.feed(text: "\r\ntwo")
        host.term.core.sync()
        await reply.value
        #expect(quotes == ["one"])
    }
}
