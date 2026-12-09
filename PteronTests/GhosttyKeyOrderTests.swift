import RexKit
import XCTest
@testable import Pteron

/// Records, in one list, what the terminal view tells the keyboard about its text and what it
/// sends to the program.
@MainActor
final class KeyOrderLog: NSObject, UITextInputDelegate, TerminalEngineDelegate {
    enum Event: Equatable {
        case selectionWill, textWill, textDid, selectionDid
        case send([UInt8])

        var isSend: Bool {
            if case .send = self { return true }
            return false
        }
    }

    var events: [Event] = []
    /// Runs when bytes are sent.
    var onSend: (() -> Void)?

    static func send(_ text: String) -> Event { .send(Array(text.utf8)) }
    /// The keyboard told that the text changed, all four calls.
    static var told: [Event] { [.selectionWill, .textWill, .textDid, .selectionDid] }
    /// The keyboard's own edit: only the send, the keyboard is not told.
    static func untold(_ bytes: [UInt8]) -> [Event] { [.send(bytes)] }
    /// A change the keyboard did not make: told, then sent.
    static func toldThenSent(_ bytes: [UInt8]) -> [Event] { told + [.send(bytes)] }

    func selectionWillChange(_ textInput: (any UITextInput)?) { events.append(.selectionWill) }
    func textWillChange(_ textInput: (any UITextInput)?) { events.append(.textWill) }
    func selectionDidChange(_ textInput: (any UITextInput)?) { events.append(.selectionDid) }
    func textDidChange(_ textInput: (any UITextInput)?) { events.append(.textDid) }

    @available(iOS 18.4, *)
    func conversationContext(_ context: UIConversationContext?, didChange textInput: (any UITextInput)?) {}

    func engineGridChanged(cols: Int, rows: Int) {}
    func engineSend(_ bytes: [UInt8]) {
        events.append(.send(bytes))
        onSend?()
    }
}

/// A phrase as dictation hands it over.
@MainActor
private final class Phrase: UIDictationPhrase {
    private let said: String
    init(_ said: String) {
        self.said = said
        super.init()
    }
    override var text: String { said }
}

/// Which keyboard text is one plain key (`GhosttyPlainInsertion`).
@MainActor
final class GhosttyPlainInsertionTests: XCTestCase {
    private typealias Edit = GhosttyInputEdit

    /// Puts `text` into `doc` as the view does and says whether it was a plain key.
    private func plain(_ text: String, into doc: inout GhosttyInputDocument, dictation: Bool = false) -> Bool {
        let before = GhosttyPlainInsertion(before: doc)
        let edit = doc.insert(text)
        return before.holds(text, edit: edit, after: doc, dictation: dictation)
    }

    func testOneCharacterAtTheProgramsCursorIsPlain() {
        var doc = GhosttyInputDocument()
        for text in ["a", " ", "é", "e\u{301}", "日", "😀", "👨‍👩‍👧"] {
            XCTAssertTrue(plain(text, into: &doc), text.debugDescription)
        }
        XCTAssertEqual(doc.text, "a ée\u{301}日😀👨‍👩‍👧")
    }

    func testMoreThanOneCharacterIsNotPlain() {
        var doc = GhosttyInputDocument()
        for text in ["ls", "hello world", "日本", "😀😀", ""] {
            XCTAssertFalse(plain(text, into: &doc), text.debugDescription)
        }
        XCTAssertFalse(plain("\n", into: &doc), "Return is not text on the line")
    }

    func testTextThatEndsOrFollowsACompositionIsNotPlain() {
        var doc = GhosttyInputDocument()
        doc.setMarked("か", selection: NSRange(location: 1, length: 0))
        XCTAssertFalse(plain("可", into: &doc), "an input method's commit")
        XCTAssertFalse(doc.isComposing)
        XCTAssertTrue(plain("a", into: &doc), "the next key is plain again")
        // Marked text left after the edit: asked of the document, whatever made it.
        var composing = GhosttyInputDocument()
        composing.setMarked("n", selection: NSRange(location: 1, length: 0))
        let key = GhosttyPlainInsertion(composing: false, selected: 0)
        XCTAssertFalse(key.holds("a", edit: Edit(text: "a"), after: composing, dictation: false))
    }

    func testTextOverASelectionOrAwayFromTheProgramsCursorIsNotPlain() {
        var doc = GhosttyInputDocument()
        doc.insert("word")
        doc.select(NSRange(location: 0, length: 4))
        XCTAssertFalse(plain("w", into: &doc), "it replaces what was selected")
        // The keyboard moved its caret: the program's line is edited, not typed at.
        var moved = GhosttyInputDocument()
        moved.insert("ab")
        moved.select(NSRange(location: 1, length: 0))
        XCTAssertFalse(plain("x", into: &moved))
        XCTAssertEqual(moved.text, "axb")
    }

    func testDictationIsNotPlainAndIsAskedLast() {
        var doc = GhosttyInputDocument()
        XCTAssertFalse(plain("a", into: &doc, dictation: true))
        // Text that is not plain anyway never asks.
        var asked = 0
        func dictation() -> Bool {
            asked += 1
            return false
        }
        let before = GhosttyPlainInsertion(before: doc)
        let edit = doc.insert("two words")
        XCTAssertFalse(before.holds("two words", edit: edit, after: doc, dictation: dictation()))
        XCTAssertEqual(asked, 0)
        let again = GhosttyPlainInsertion(before: doc)
        let key = doc.insert("b")
        XCTAssertTrue(again.holds("b", edit: key, after: doc, dictation: dictation()))
        XCTAssertEqual(asked, 1)
    }

    func testAKeyThatFillsTheShadowDocumentIsNotPlain() {
        var doc = GhosttyInputDocument()
        doc.insert(String(repeating: "a", count: GhosttyPlainInsertion.longestLine - 1))
        XCTAssertTrue(plain("b", into: &doc), "the last key that fits")
        XCTAssertFalse(plain("c", into: &doc), "the document is reset after this one, which tells the keyboard")
    }
}

/// Whether the keyboard is told (`UITextInputDelegate`) of a change to the shadow document, and
/// where that falls against the send to the program. The keyboard's own edits tell it nothing:
/// to iOS a told change is an outside edit, which drops its input state and ends dictation. A
/// change the keyboard did not make (a reset, a refused replacement, the key bar's printable
/// key) tells it, then sends. Each test names which it proves.
@MainActor
final class GhosttyKeyOrderTests: XCTestCase {
    private typealias P = GhosttyInputProbe
    private typealias Log = KeyOrderLog

    private func makeView(_ setup: String = "") -> (GhosttyTerminalView, KeyOrderLog) {
        let view = GhosttyTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), fontSize: 12, cols: 40, rows: 10)
        let log = KeyOrderLog()
        view.engineDelegate = log
        view.inputDelegate = log
        view.feed(text: setup)
        view.core.sync()
        return (view, log)
    }

    private func down(_ view: GhosttyTerminalView, _ spelling: String) -> Bool {
        guard let p = P.press(spelling) else {
            XCTFail("bad chord \(spelling)")
            return false
        }
        return view.hardwareKeyDown(usage: p.usage, flags: p.flags, characters: p.characters, charactersIgnoringModifiers: p.ignoringModifiers)
    }

    private func range(_ view: GhosttyTerminalView, _ from: Int, _ to: Int) -> UITextRange {
        view.textRange(from: view.position(from: view.beginningOfDocument, offset: from)!,
                       to: view.position(from: view.beginningOfDocument, offset: to)!)!
    }

    /// The bug: dictation stopped after about a word, because every edit it made was told back
    /// to the keyboard as an outside edit. A dictated run of insertions, a revision and a
    /// phrase, in an agent's pane, sends each edit and tells the keyboard nothing.
    func testADictatedRunTellsTheKeyboardNothing() {
        let (view, log) = makeView()
        view.wantTypingAids(.prose)
        view.inputState.layoutLanguage = "dictation"
        view.insertText("list")
        view.insertText(" the files")
        // Dictation revises a phrase it already put in.
        view.replace(range(view, 4, 8), withText: "")
        view.insertDictationResult([Phrase(" now")])
        view.insertText(".")
        XCTAssertEqual(view.inputState.document.text, "list files now.")
        XCTAssertEqual(log.events.filter { !$0.isSend }, [], "the keyboard was never told")
        XCTAssertEqual(log.events.count, 5, "one write per edit")
        view.inputState.layoutLanguage = nil
    }

    /// Untold: a plain key is only sent, and the shadow document has it when it is.
    func testAPlainKeyIsSentAndTheKeyboardIsNotTold() {
        let (view, log) = makeView()
        var documentAtSend: String?
        log.onSend = { documentAtSend = view.inputState.document.text }
        view.insertText("a")
        XCTAssertEqual(log.events, Log.untold(P.bytes("a")))
        XCTAssertEqual(documentAtSend, "a", "the shadow document has the key when it is sent")
        log.events = []
        view.insertText("b")
        XCTAssertEqual(log.events, Log.untold(P.bytes("b")), "and so has every key after it")
        XCTAssertEqual(documentAtSend, "ab")
    }

    /// Untold: a composition's updates (which send nothing), its commit by `insertText`, and
    /// its commit by `unmarkText`.
    func testAJapaneseCompositionTellsTheKeyboardNothing() {
        let (view, log) = makeView()
        view.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0))
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        view.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0))
        XCTAssertEqual(log.events, [], "composing sends nothing and tells nothing")
        view.insertText("日本")
        XCTAssertEqual(log.events, Log.untold(P.bytes("日本")))

        // A commit of one character is still a commit.
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
        log.events = []
        view.insertText("可")
        XCTAssertEqual(log.events, Log.untold(P.bytes("可")))

        view.setMarkedText("き", selectedRange: NSRange(location: 1, length: 0))
        log.events = []
        view.unmarkText()
        XCTAssertEqual(log.events, Log.untold(P.bytes("き")))

        // The key after the composition is plain.
        log.events = []
        view.insertText("a")
        XCTAssertEqual(log.events, Log.untold(P.bytes("a")))
    }

    /// Untold: a dictated phrase of any length, and a single character while the keyboard is in
    /// its dictation mode.
    func testDictationTellsTheKeyboardNothing() {
        let (view, log) = makeView()
        view.insertDictationResult([Phrase("list "), Phrase("files")])
        XCTAssertEqual(log.events, Log.untold(P.bytes("list files")))
        log.events = []
        view.insertDictationResult([Phrase("a")])
        XCTAssertEqual(log.events, Log.untold(P.bytes("a")), "one character, but dictated")
        XCTAssertFalse(view.inputState.dictating)

        log.events = []
        view.inputState.layoutLanguage = "dictation"
        view.insertText("b")
        XCTAssertEqual(log.events, Log.untold(P.bytes("b")))
        view.inputState.layoutLanguage = nil
        log.events = []
        view.insertText("c")
        XCTAssertEqual(log.events, Log.untold(P.bytes("c")), "dictation over: a plain key")
    }

    /// The keyboard's input mode is read once, not for every key, and again after the mode
    /// changes or the keyboard comes or goes.
    func testTheInputModeIsReadOncePerMode() {
        let (view, _) = makeView()
        func read() -> Bool {
            if case .some = view.inputState.modeLanguage { return true }
            return false
        }
        XCTAssertFalse(read(), "not read before a key needs it")
        view.insertText("a")
        XCTAssertTrue(read(), "read for the first plain key, and kept")
        view.insertText("two words")
        XCTAssertTrue(read())
        NotificationCenter.default.post(name: UITextInputMode.currentInputModeDidChangeNotification, object: nil)
        XCTAssertFalse(read(), "a new mode is read again")
    }

    /// Untold: more than one character at once, a replacement the view makes
    /// (`replace(_:withText:)`), the keyboard's selection (`selectedTextRange`), and one
    /// character over that selection.
    func testTheKeyboardsReplacementsAndSelectionTellItNothing() {
        let (view, log) = makeView()
        view.insertText("hello word")
        XCTAssertEqual(log.events, Log.untold(P.bytes("hello word")), "a word at once is a suggestion or a paste")
        log.events = []
        view.replace(range(view, 6, 10), withText: "world")
        XCTAssertEqual(log.events, Log.untold([0x7f, 0x7f, 0x7f, 0x7f] + P.bytes("world")))

        // One character over a selection: the selection goes first.
        log.events = []
        view.selectedTextRange = range(view, 6, 11)
        XCTAssertEqual(log.events, [], "selecting sends nothing and tells nothing")
        view.insertText("w")
        XCTAssertEqual(log.events, Log.untold([0x7f, 0x7f, 0x7f, 0x7f, 0x7f] + P.bytes("w")))
        XCTAssertEqual(view.inputState.document.text, "hello w")
    }

    /// Told, nothing sent: a replacement of text the shadow no longer holds (reset since the
    /// keyboard read it) is refused, and the keyboard reads the text again.
    func testARefusedReplacementTellsTheKeyboard() {
        let (view, log) = makeView()
        view.insertText("ab")
        view.sendKeyLeft()
        log.events = []
        view.replace(GhosttyTextRange(NSRange(location: 0, length: 2)), withText: "xy")
        XCTAssertEqual(log.events, Log.told)
        XCTAssertEqual(view.inputState.document.text, "")
    }

    /// Untold: one emoji, one joined emoji and one wide character are each one plain key.
    func testAnEmojiOrAWideCharacterIsAPlainKey() {
        let (view, log) = makeView()
        for text in ["😀", "👨‍👩‍👧", "日", "é"] {
            log.events = []
            view.insertText(text)
            XCTAssertEqual(log.events, Log.untold(P.bytes(text)), text.debugDescription)
        }
    }

    /// Untold: Backspace, with typed text and with none left.
    func testBackspaceTellsTheKeyboardNothing() {
        let (view, log) = makeView()
        view.insertText("a")
        log.events = []
        view.deleteBackward()
        XCTAssertEqual(log.events, Log.untold([0x7f]))
        // With nothing of ours left the program still gets one.
        log.events = []
        view.deleteBackward()
        XCTAssertEqual(log.events, Log.untold([0x7f]))
    }

    /// Told, then sent: the key bar's own keys and raw sends after typed text (the shadow is
    /// reset), and its printable key (the app typed it into the shadow). A letter typed after
    /// the bar's one-shot ctrl is the keyboard's own: sent with the modifier, untold.
    func testTheKeyBarsKeysTellTheKeyboardAndItsModifierRidesAPlainKey() {
        let (view, log) = makeView()
        view.insertText("a")
        log.events = []
        view.sendKeyLeft()
        XCTAssertEqual(log.events, Log.toldThenSent(P.bytes("\u{1b}[D")))
        view.insertText("b")
        log.events = []
        view.send(data: [0x09][...])
        XCTAssertEqual(log.events, Log.toldThenSent([0x09]))
        // Nothing typed since: there is nothing to tell the keyboard.
        log.events = []
        view.sendKeyUp()
        XCTAssertEqual(log.events, [Log.send("\u{1b}[A")])

        log.events = []
        view.send(data: [0x2f][...])
        XCTAssertEqual(log.events, Log.toldThenSent(P.bytes("/")), "the bar's `/` is kept in the shadow")
        XCTAssertEqual(view.inputState.document.text, "/")

        log.events = []
        view.controlModifier = true
        view.insertText("c")
        XCTAssertEqual(log.events, Log.untold([0x03]))
        XCTAssertFalse(view.controlModifier, "the one-shot modifier was taken with the key")
    }

    /// Told, then sent: typed text the app sends (`send(txt:)`) and a paste, after typed text.
    func testARawSendOrAPasteAfterTypedTextTellsTheKeyboard() {
        let (view, log) = makeView()
        view.insertText("a")
        log.events = []
        view.send(txt: "ls")
        XCTAssertEqual(log.events, Log.toldThenSent(P.bytes("ls")))
        view.insertText("b")
        log.events = []
        view.pasteText("hi")
        XCTAssertEqual(log.events, Log.toldThenSent(P.bytes("hi")))
    }

    /// Told, then sent: a key that takes the shadow past its longest line resets it.
    func testAnOverLongLineTellsTheKeyboard() {
        let (view, log) = makeView()
        let line = String(repeating: "a", count: GhosttyPlainInsertion.longestLine)
        view.insertText(line)
        XCTAssertEqual(log.events, Log.untold(P.bytes(line)), "the longest line still fits")
        log.events = []
        view.insertText("b")
        XCTAssertEqual(log.events, Log.toldThenSent(P.bytes("b")))
        XCTAssertTrue(view.inputState.document.isEmpty)
    }

    /// Untold: a hardware key that types (it comes back through the text system, and is sent
    /// as that key). Told, then sent: a hardware key encoded here (an arrow) after typed text.
    func testAHardwareKeyThatTypesIsAPlainKey() {
        let (view, log) = makeView(P.kittyAll)
        XCTAssertFalse(down(view, "shift+a"))
        XCTAssertEqual(log.events, [], "handed to the text system")
        view.insertText("A")
        XCTAssertEqual(log.events, Log.untold(P.bytes("\u{1b}[97:65;2;65u")), "sent as the key that typed it")
        XCTAssertNil(view.inputState.pending)

        log.events = []
        XCTAssertTrue(down(view, "up"))
        XCTAssertEqual(log.events, Log.toldThenSent(P.bytes("\u{1b}[1;1:1A")))
        if let usage = P.usage("up") { view.hardwareKeyUp(usage: usage) }
    }

    /// Told, then sent: a Return after typed text (the line the keyboard edited is over); with
    /// nothing typed there is nothing to tell.
    func testReturnTellsTheKeyboard() {
        let (view, log) = makeView()
        view.insertText("a")
        log.events = []
        view.insertText("\n")
        XCTAssertEqual(log.events, Log.toldThenSent([0x0d]))
        log.events = []
        view.insertText("\n")
        XCTAssertEqual(log.events, [.send([0x0d])])
    }
}
