import UIKit
import GhosttyVt

/// What the program must get so that its line matches an edit of the shadow document: move its
/// cursor, delete before it, then type.
struct GhosttyInputEdit: Equatable {
    /// Arrow keys first: negative is Left, positive Right, in characters.
    var move = 0
    /// Backspace keys, after the move.
    var backspaces = 0
    /// Text typed last. It can be longer than what the keyboard inserted: text that stood between
    /// the edit and the program's cursor was deleted on the way and is typed again.
    var text = ""

    var isEmpty: Bool { move == 0 && backspaces == 0 && text.isEmpty }
}

/// The text the keyboard believes it is editing.
///
/// A terminal has no document, but iOS's input methods, dictation and the space-bar trackpad need
/// one (`UITextInput`): marked text to compose in, a range to replace when dictation revises a
/// phrase, a caret to move. This is a shadow of what was typed since the last Return.
/// Offsets are UTF-16, as `UITextInput` counts.
///
/// The keyboard edits anywhere in this text, but the program only deletes before its own cursor.
/// So the document also knows where the program's cursor is in the text (`programCaret`), and
/// every change returns the keys that make the same change there (`GhosttyInputEdit`): Backspace
/// from the program's cursor back to the start of the edit, the new text, then the text that was
/// deleted on the way.
struct GhosttyInputDocument: Equatable {
    private(set) var text = ""
    /// The caret (length 0) or the keyboard's selection.
    private(set) var selected = NSRange(location: 0, length: 0)
    /// Text an input method is still composing. It has not been sent to the program.
    private(set) var marked: NSRange?
    /// Where the program's cursor is in `text`. Never inside the marked text.
    private(set) var programCaret = 0
    /// Where `text` came whole, in UTF-16 units: more than one character in one insertion, or a
    /// replacement. Dictation's text comes so (a swiped word and a tapped suggestion too), text
    /// typed key by key does not (`isRevision(_:with:)`). It follows the text through every edit.
    private var cameWhole = IndexSet()
    /// Where `text` is not known to be on the program's line, in UTF-16 units: what was sent
    /// before a drop (`loseSent()`). The keyboard still has it, but no key is sent for it: no
    /// Backspace, no arrow, and it is not typed again. It follows the text through every edit.
    private var lost = IndexSet()

    var length: Int { (text as NSString).length }
    var isEmpty: Bool { text.isEmpty }
    var isComposing: Bool { marked != nil }

    /// `r` cut to the document and moved off the middle of a character.
    func clamped(_ r: NSRange) -> NSRange {
        let n = length
        let start = max(0, min(r.location, n)), end = max(start, min(r.location + r.length, n))
        guard start < end else { return NSRange(location: start, length: 0) }
        let s = text as NSString
        let a = s.rangeOfComposedCharacterSequence(at: start).location
        let b = NSMaxRange(s.rangeOfComposedCharacterSequence(at: end - 1))
        return NSRange(location: a, length: b - a)
    }

    func substring(_ r: NSRange) -> String {
        (text as NSString).substring(with: clamped(r))
    }

    private func slice(_ from: Int, _ to: Int) -> String {
        to > from ? (text as NSString).substring(with: NSRange(location: from, length: to - from)) : ""
    }

    /// The part of `slice` that is on the program's line.
    private func onLine(_ from: Int, _ to: Int) -> String {
        guard !lost.isEmpty, to > from else { return slice(from, to) }
        return IndexSet(integersIn: from..<to).subtracting(lost).rangeView.map { slice($0.lowerBound, $0.upperBound) }.joined()
    }

    /// Whether `r` holds text that is not known to be on the program's line.
    func isLost(_ r: NSRange) -> Bool {
        let r = clamped(r)
        return r.length > 0 && lost.intersects(integersIn: r.location..<NSMaxRange(r))
    }

    mutating func reset() {
        self = GhosttyInputDocument()
    }

    /// Text sent from here was dropped or may not have arrived, so where the program's line
    /// stands is not known: none of it may be deleted or moved over any more. The text itself and
    /// a composition stay as the keyboard knows them, so dictation and an input method go on.
    mutating func loseSent() {
        lost = IndexSet(integersIn: 0..<length)
        if let m = marked { lost.remove(integersIn: m.location..<NSMaxRange(m)) }
    }

    mutating func select(_ r: NSRange) {
        selected = clamped(r)
    }

    /// Moves the marks of `set` with the text as `n` units replace `r`; the new ones have none.
    private static func follow(_ set: inout IndexSet, _ r: NSRange, _ n: Int) {
        // A key at the line's end moves nothing.
        guard let last = set.last, last >= r.location else { return }
        let end = NSMaxRange(r)
        var moved = IndexSet()
        for run in set.rangeView {
            if run.lowerBound < r.location {
                moved.insert(integersIn: run.lowerBound..<min(run.upperBound, r.location))
            }
            if run.upperBound > end {
                moved.insert(integersIn: (max(run.lowerBound, end) + n - r.length)..<(run.upperBound + n - r.length))
            }
        }
        set = moved
    }

    /// `whole`: `s` came whole (`cameWhole`).
    private mutating func splice(_ r: NSRange, _ s: String, whole: Bool = false) {
        text = (text as NSString).replacingCharacters(in: r, with: s)
        let n = (s as NSString).length
        Self.follow(&cameWhole, r, n)
        Self.follow(&lost, r, n)
        if whole, n > 0 { cameWhole.insert(integersIn: r.location..<(r.location + n)) }
    }

    /// True when replacing `range` with `s` can only be a revision of text that came whole, as
    /// dictation revises its last guess, and not the correction of a word typed key by key. No
    /// public call says that dictation is on, so the text's own history does:
    ///
    /// - Nothing is replaced: the text is new.
    /// - It holds text that came whole and no word typed key by key. A guess can grow by pieces
    ///   of one character, which look like keys: spaces, a letter or digit that starts a word,
    ///   and marks that end one. A character typed onto a word that came whole, or a code mark
    ///   inside a word (`a.tsx`), makes it typed.
    /// - The range is one character, such a first guess: a digit, which the keyboard never
    ///   corrects, or a letter that grows into several words (`I` to `I think`), which a
    ///   correction of one letter never does.
    func isRevision(_ range: NSRange, with s: String) -> Bool {
        let r = clamped(range)
        guard r.length > 0 else { return true }
        var at = r.location
        var first: Character?
        var count = 0
        var whole = false
        // A word may start here; the word has ended with a `.` or `:` that came as a key.
        var starts = true, ended = false
        var previous: Character?
        for c in slice(r.location, NSMaxRange(r)) {
            let units = at..<(at + c.utf16.count)
            at = units.upperBound
            if c.isWhitespace {
                starts = true
                ended = false
                continue
            }
            count += 1
            // A time or a decimal (`5:30`), not a file name.
            if ended, c.isNumber, previous?.isNumber == true {
                ended = false
                starts = true
            }
            defer { if !ended { previous = c } }
            if cameWhole.contains(integersIn: units) {
                if ended { return false }
                whole = true
                starts = false
            } else if first != nil, c == "." || c == ":" {
                ended = true
            } else if ended {
                return false
            } else if first != nil, c.isPunctuation, !TypingAids.codeMarks.contains(c) {
                starts = true
            } else if starts, c.isLetter || c.isNumber {
                starts = false
            } else {
                return false
            }
            if first == nil { first = c }
        }
        if whole { return true }
        // Several keys, or only spaces (the keyboard's period shortcut).
        guard count == 1, let first else { return false }
        if first.isNumber { return true }
        let new = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return new.contains(where: \.isWhitespace) && new.prefix(1).lowercased() == String(first).lowercased()
    }

    /// Replaces sent text `r` (clamped, no marked text in the document) with `s`, and returns the
    /// keys that do the same on the program's line. The program's cursor ends where it was in
    /// the text: after what stood behind the edit, or right after `s` if it had to move there.
    private mutating func change(_ r: NSRange, to s: String, whole: Bool = false) -> GhosttyInputEdit {
        var edit = GhosttyInputEdit()
        let n = (s as NSString).length
        let end = NSMaxRange(r)
        if programCaret >= end {
            // Delete back to the start of the edit, taking the text behind it too, and type
            // that text again after the new one.
            let tail = onLine(end, programCaret)
            edit.backspaces = onLine(r.location, programCaret).count
            edit.text = s + tail
            programCaret += n - r.length
        } else {
            // The program's cursor is before the end of the edit (the space-bar trackpad moved
            // it): go to the end first.
            edit.move = onLine(programCaret, end).count
            edit.backspaces = onLine(r.location, end).count
            edit.text = s
            programCaret = r.location + n
        }
        splice(r, s, whole: whole)
        return edit
    }

    /// Takes the marked text out. It never reached the program.
    private mutating func dropMarked() {
        guard let m = marked.map(clamped) else { return }
        splice(m, "")
        marked = nil
        if programCaret >= NSMaxRange(m) { programCaret -= m.length } else if programCaret > m.location { programCaret = m.location }
        selected = NSRange(location: m.location, length: 0)
    }

    /// Typed or committed text: replaces the marked text, else the selection. The caret ends after it.
    /// `dictated`: known to be dictation's, so it came whole even when it is one character.
    @discardableResult
    mutating func insert(_ s: String, dictated: Bool = false) -> GhosttyInputEdit {
        dropMarked()
        let r = clamped(selected)
        let severalCharacters = !s.isEmpty && s.index(after: s.startIndex) != s.endIndex
        let edit = change(r, to: s, whole: dictated || severalCharacters)
        selected = NSRange(location: r.location + (s as NSString).length, length: 0)
        return edit
    }

    /// An input method's text in progress. `selection` is relative to `s`. Composing sends
    /// nothing, unless it starts over a selection of sent text: that text goes.
    @discardableResult
    mutating func setMarked(_ s: String?, selection: NSRange) -> GhosttyInputEdit {
        var edit = GhosttyInputEdit()
        if marked == nil {
            let sel = clamped(selected)
            if sel.length > 0 { edit = change(sel, to: "") }
            selected = NSRange(location: sel.location, length: 0)
        } else {
            dropMarked()
        }
        let at = selected.location
        let new = s ?? ""
        let n = (new as NSString).length
        guard n > 0 else { return edit }
        splice(NSRange(location: at, length: 0), new)
        // The program's cursor stays before the composed text, or keeps its place behind it.
        if programCaret > at { programCaret += n }
        marked = NSRange(location: at, length: n)
        let start = max(0, min(selection.location, n)), len = max(0, min(selection.length, n - start))
        selected = clamped(NSRange(location: at + start, length: len))
        return edit
    }

    /// Ends composition and returns the composed text, which the caller commits with `insert`.
    /// The marked range stays until then, so the commit replaces it.
    func markedText() -> String? {
        marked.map { substring($0) }
    }

    /// The keyboard's delete key.
    mutating func deleteBackward() -> GhosttyInputEdit {
        if marked != nil {
            // Composed text never reached the program: drop it here only.
            dropMarked()
            return GhosttyInputEdit()
        }
        let sel = clamped(selected)
        if sel.length > 0 { return delete(sel) }
        guard sel.location > 0 else {
            // Nothing of ours before the caret (after a paste, a Return, a prompt that was already
            // there): the program still has something to delete, before the start of this text.
            let edit = GhosttyInputEdit(move: -onLine(0, programCaret).count, backspaces: 1)
            programCaret = 0
            return edit
        }
        return delete((text as NSString).rangeOfComposedCharacterSequence(at: sel.location - 1))
    }

    /// Deletes `r` for the delete key. The key always deletes something: with nothing of `r` on
    /// the program's line, one character before it, as with an empty document. That may be one of
    /// this text, which is then not counted on any more.
    private mutating func delete(_ r: NSRange) -> GhosttyInputEdit {
        let nothing = onLine(r.location, NSMaxRange(r)).isEmpty
        var edit = change(r, to: "")
        if nothing {
            edit.backspaces += 1
            if let last = IndexSet(integersIn: 0..<r.location).subtracting(lost).last {
                let c = (text as NSString).rangeOfComposedCharacterSequence(at: last)
                lost.insert(integersIn: c.location..<NSMaxRange(c))
            }
        }
        selected = NSRange(location: r.location, length: 0)
        return edit
    }

    /// The system replaces text that was already sent (dictation revising a phrase, a correction
    /// picked from the keyboard's bar).
    mutating func replace(_ range: NSRange, with s: String) -> GhosttyInputEdit {
        dropMarked()
        let r = clamped(range)
        let edit = change(r, to: s, whole: true)
        let n = (s as NSString).length
        if NSMaxRange(r) <= selected.location {
            selected = clamped(NSRange(location: selected.location - r.length + n, length: selected.length))
        } else if r.location < NSMaxRange(selected) {
            selected = NSRange(location: r.location + n, length: 0)
        }
        return edit
    }

    /// Moves the caret by whole characters (the space-bar trackpad), and the program's cursor
    /// with it: the caller sends one arrow key per character asked for. Returns how far the
    /// program's cursor went in the text; less than asked means it left what was typed, where
    /// the document no longer knows the line. So does text that never reached the program.
    @discardableResult
    mutating func moveCaret(by characters: Int) -> Int {
        selected = NSRange(location: offset(clamped(selected).location, movedBy: characters).at, length: 0)
        let program = offset(programCaret, movedBy: characters)
        let from = min(program.at, programCaret), to = max(program.at, programCaret)
        if isLost(NSRange(location: from, length: to - from)) { return 0 }
        programCaret = program.at
        return program.moved
    }

    private func offset(_ from: Int, movedBy characters: Int) -> (at: Int, moved: Int) {
        let s = text as NSString
        var at = max(0, min(from, s.length))
        var left = characters
        while left < 0, at > 0 {
            at = s.rangeOfComposedCharacterSequence(at: at - 1).location
            left += 1
        }
        while left > 0, at < s.length {
            at = NSMaxRange(s.rangeOfComposedCharacterSequence(at: at))
            left -= 1
        }
        return (at, characters - left)
    }
}

final class GhosttyTextPosition: UITextPosition {
    let offset: Int
    init(_ offset: Int) {
        self.offset = offset
        super.init()
    }
}

final class GhosttyTextRange: UITextRange {
    let range: NSRange
    init(_ range: NSRange) {
        self.range = range
        super.init()
    }
    override var start: UITextPosition { GhosttyTextPosition(range.location) }
    override var end: UITextPosition { GhosttyTextPosition(NSMaxRange(range)) }
    override var isEmpty: Bool { range.length == 0 }
}

/// Keyboard state of one Ghostty view.
@MainActor
final class GhosttyInputState {
    var document = GhosttyInputDocument()
    /// A hardware key handed to the text system, until its text comes back (`Route.textInput`).
    var pending: (usage: Int, key: GhosttyInputKey)?
    /// Hardware keys whose press was encoded, by HID usage, for their release (the Kitty
    /// protocol can report it).
    var down: [Int: GhosttyInputKey] = [:]
    /// Repeats the held key that was encoded here (`KeyRepeater`).
    var keyRepeat = KeyRepeater()
    /// The hardware keyboard's language, for what Option means (`GhosttyInputKeymap.optionRole`).
    /// It is also where dictation shows ("dictation"; `GhosttyPlainInsertion`).
    /// Nil: the view's input mode says. Tests set it.
    var layoutLanguage: String?
    /// Which screen the hands type at: goes up as an early picture comes over the pane and as it goes
    /// (`GhosttyTerminalView.letGoOfTyping`). What began at one screen never ends at another.
    var screens = 0
    /// The text of the hardware keys that were down as the screen changed, by HID usage: UIKit goes on
    /// repeating the one it types.
    var heldOver: [Int: String] = [:]
    /// The screen that was last typed at, or that dictation began at.
    var freshAt = 0
    /// Last point of a space-bar trackpad drag.
    var floatingCursor: CGPoint?
    /// True while `insertDictationResult` puts its text in.
    var dictating = false
    /// The language of the keyboard's input mode as last read (`.some(nil)`: it has none), or
    /// nil when it must be read again: the mode changed, or the keyboard came or went. Asking
    /// UIKit for it costs about 0.2 ms, too much for every key.
    var modeLanguage: String??
}

// MARK: UITextInput

/// Full `UITextInput`, not just `UIKeyInput`, because these need it: input methods that
/// compose (Chinese, Japanese, Korean, and dead keys on a hardware keyboard), dictation, and
/// the space-bar trackpad. Marked text is not drawn in the terminal: the keyboard's candidate
/// bar shows it, and it is sent when committed.
extension GhosttyTerminalView: UITextInput {
    private var document: GhosttyInputDocument { inputState.document }

    /// Changes the shadow document and tells the keyboard: for a change the keyboard did not
    /// make (a reset, a refused replacement, the key bar's printable key, the space-bar
    /// trackpad's caret), so it reads the text again. The keyboard's own edits (`insertText`,
    /// `deleteBackward`, marked text, a made replacement, its selection) change
    /// `inputState.document` directly and tell it nothing: they leave the text as the keyboard
    /// expects, and to iOS a call here is an outside edit, which drops the keyboard's input
    /// state and ends dictation.
    func editInputDocument<R>(_ body: (inout GhosttyInputDocument) -> R) -> R {
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        let r = body(&inputState.document)
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
        return r
    }

    /// Forgets what was typed: the line it shadowed is gone (Return) or was edited some other way.
    func resetInputDocument() {
        guard !document.isEmpty || document.isComposing else { return }
        editInputDocument { $0.reset() }
    }

    /// Text typed here was dropped on its way to the program, or may not have arrived
    /// (`TerminalStream.onInputDropped`). The keyboard is not told: its text is as it was, and
    /// telling it would end dictation. A correction of that text is refused later (`replace`).
    func sentInputDropped() {
        guard !document.isEmpty else { return }
        inputState.document.loseSent()
    }

    private func nsRange(_ r: UITextRange) -> NSRange? {
        if let r = r as? GhosttyTextRange { return r.range }
        guard let a = r.start as? GhosttyTextPosition, let b = r.end as? GhosttyTextPosition else { return nil }
        return NSRange(location: min(a.offset, b.offset), length: abs(b.offset - a.offset))
    }

    // Text

    func text(in range: UITextRange) -> String? {
        nsRange(range).map { document.substring($0) }
    }

    func replace(_ range: UITextRange, withText text: String) {
        guard let r = nsRange(range), !document.isComposing else { return }
        if isDictating, isLeftOver(text, dictated: true) { return editInputDocument { _ in } }
        // Not made: a replacement of text the shadow no longer holds (it was reset since the
        // keyboard read it), where what stands on the program's line is unknown; and, while the
        // keyboard corrects, a correction of a path, a flag or a shell command
        // (`TypingAids.keepsTyped`), or any correction once the agent has left the pane and the
        // keyboard still has the agent's aids (they change when it next comes up). Nothing is
        // sent, and the keyboard is told the text changed, so it reads it again. A revision of
        // text that came whole is no correction and is always made: dictation replaces its last
        // guess this way, and cancels when it does not find that guess in the text.
        let outside = NSMaxRange(r) > document.length
        let revising = isDictating || document.isRevision(r, with: text)
        // A correction of a word that was dropped, or of which a part was: what is left of it at
        // the program is unknown, so the shadow starts over. A revision goes on: its new text is
        // typed, and nothing is deleted for the part that was dropped.
        if !outside, !revising, document.isLost(r) { return resetInputDocument() }
        let correcting = typingAids.corrects && !revising
        if outside || (correcting && (!wantedTypingAids.corrects || TypingAids.keepsTyped(document.text, replacing: r))) {
            editInputDocument { _ in }
            return
        }
        // Made as the keyboard asked: it is not told.
        sendEdit(inputState.document.replace(r, with: text))
    }

    /// The keyboard's own caret or selection: it is not told.
    var selectedTextRange: UITextRange? {
        get { GhosttyTextRange(document.selected) }
        set {
            guard let newValue, let r = nsRange(newValue), document.clamped(r) != document.selected else { return }
            inputState.document.select(r)
        }
    }

    var markedTextRange: UITextRange? { document.marked.map { GhosttyTextRange($0) } }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        sendEdit(inputState.document.setMarked(markedText, selection: selectedRange))
    }

    func unmarkText() {
        guard let composed = document.markedText() else { return }
        if composed.isEmpty {
            sendEdit(inputState.document.setMarked(nil, selection: NSRange(location: 0, length: 0)))
        } else {
            insertText(composed)
        }
    }

    // Positions

    var beginningOfDocument: UITextPosition { GhosttyTextPosition(0) }
    var endOfDocument: UITextPosition { GhosttyTextPosition(document.length) }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let a = fromPosition as? GhosttyTextPosition, let b = toPosition as? GhosttyTextPosition else { return nil }
        return GhosttyTextRange(document.clamped(NSRange(location: min(a.offset, b.offset), length: abs(b.offset - a.offset))))
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let p = position as? GhosttyTextPosition else { return nil }
        let to = p.offset + offset
        guard to >= 0, to <= document.length else { return nil }
        return GhosttyTextPosition(document.clamped(NSRange(location: to, length: 0)).location)
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        let forward = direction == .right || direction == .down
        return self.position(from: position, offset: forward ? offset : -offset)
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let a = position as? GhosttyTextPosition, let b = other as? GhosttyTextPosition else { return .orderedSame }
        return a.offset < b.offset ? .orderedAscending : a.offset > b.offset ? .orderedDescending : .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let a = from as? GhosttyTextPosition, let b = toPosition as? GhosttyTextPosition else { return 0 }
        return b.offset - a.offset
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        direction == .left || direction == .up ? range.start : range.end
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let p = position as? GhosttyTextPosition else { return nil }
        if direction == .left || direction == .up { return GhosttyTextRange(NSRange(location: 0, length: p.offset)) }
        return GhosttyTextRange(NSRange(location: p.offset, length: max(0, document.length - p.offset)))
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection { .leftToRight }
    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    // Geometry. The document is one line at the terminal's cursor.

    /// Where the keyboard should think the caret is. Only an input method's candidate window
    /// (hardware keyboard) uses the exact place, so the terminal is asked for its cursor only
    /// while composing; that read takes the terminal lock.
    private var inputCaretRect: CGRect {
        let cell = cellSize
        guard document.isComposing else {
            return CGRect(x: 0, y: max(0, bounds.maxY - cell.height), width: cell.width, height: cell.height)
        }
        let c = core.cursorPosition
        return CGRect(x: CGFloat(c.x) * cell.width, y: CGFloat(c.y) * cell.height, width: cell.width, height: cell.height)
    }

    func firstRect(for range: UITextRange) -> CGRect { inputCaretRect }
    func caretRect(for position: UITextPosition) -> CGRect { inputCaretRect }
    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }
    func closestPosition(to point: CGPoint) -> UITextPosition? { GhosttyTextPosition(document.selected.location) }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? { range.start }

    func characterRange(at point: CGPoint) -> UITextRange? {
        GhosttyTextRange(NSRange(location: 0, length: document.length))
    }

    var textInputView: UIView { self }

    // Dictation

    func insertDictationResult(_ dictationResult: [UIDictationPhrase]) {
        let text = dictationResult.map(\.text).joined()
        guard !text.isEmpty else { return }
        inputState.dictating = true
        defer { inputState.dictating = false }
        insertText(text)
    }

    // Neither changes anything: the final text may still replace the last guess after the
    // microphone stops, and what came whole stays so (`GhosttyInputDocument.isRevision`).
    func dictationRecordingDidEnd() {}
    func dictationRecognitionFailed() {}

    // The space-bar trackpad: a horizontal drag sends Left and Right; on the alternate screen a
    // vertical drag sends Up and Down.

    func beginFloatingCursor(at point: CGPoint) {
        inputState.floatingCursor = point
    }

    func updateFloatingCursor(at point: CGPoint) {
        guard let last = inputState.floatingCursor else { return }
        let dx = last.x - point.x, dy = last.y - point.y
        if abs(dx) > 5 {
            // Keep the shadow caret with the program's, so a later delete removes the right character.
            // Past either end of what was typed the shadow no longer mirrors the line: forget it.
            if editInputDocument({ $0.moveCaret(by: dx > 0 ? -1 : 1) }) == 0 { resetInputDocument() }
            sendTyped([GhosttyInputKey(dx > 0 ? GHOSTTY_KEY_ARROW_LEFT : GHOSTTY_KEY_ARROW_RIGHT)])
            inputState.floatingCursor = point
        }
        if abs(dy) > 2, core.input.modes.alternateScreen {
            sendTyped([GhosttyInputKey(dy > 0 ? GHOSTTY_KEY_ARROW_UP : GHOSTTY_KEY_ARROW_DOWN)])
            inputState.floatingCursor = point
        }
    }

    func endFloatingCursor() {
        inputState.floatingCursor = nil
    }
}
