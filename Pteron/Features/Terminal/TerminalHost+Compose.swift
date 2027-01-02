import RexKit
import UIKit

/// Compose (docs/terminal.md, Compose): the key bar's ✎ opens a card with a plain text field above
/// the keys, for one pane. Its field takes the keyboard inside the displayed key bar, as find's
/// accessory field does: the same input view, the key bar as its accessory, so the keyboard stays
/// where it is. Send writes the message through the pane's one input queue, behind the catch-up
/// fence, clears the field and closes compose as ✎ does. Compose stays open for the pane until a
/// send, ✎ or the handle closes it; whenever the pane's keyboard comes up meanwhile, the field
/// takes it.
extension TerminalHost {
    /// Called once from `init`.
    func setUpCompose() {
        let card = keyBar.compose
        card.onSend = { [weak self] in self?.sendCompose() }
        card.onClose = { [weak self] in self?.closeCompose() }
        card.onChange = { [weak self] text in self?.composeSlot.text = text }
        composeSlot.shown = { [weak self] in self?.showDraft() }
        card.takesModifiedKey = { [weak self] text in self?.keyBar.typedInCompose(text) ?? false }
        card.onFilesTap = { [weak self] tap in self?.tapFiles(tap) }
        card.onFileRemove = { [weak self] id in self?.composeSlot.remove(file: id) }
        card.attachMenu = { [weak self] in self?.composeMenu() ?? UIMenu() }
        keyBar.onCompose = { [weak self] in self?.toggleCompose() }
        // The keyboard takes the bar's new height (compose's card) from a reload of its responder.
        keyBar.onHeightChange = { [weak self] in
            guard let self else { return }
            if self.composeHoldsKeyboard {
                self.keyBar.compose.field.reloadInputViews()
            } else if self.term.isFirstResponder, self.term.inputAccessoryView === self.keyBar {
                self.term.reloadInputViews()
            }
        }
        keyBar.onPalette = { [weak self] in self?.onCommand?(.goTo(.commands)) }
        let nc = NotificationCenter.default
        for name in [UITextView.textDidBeginEditingNotification, UITextView.textDidEndEditingNotification] {
            nc.addObserver(self, selector: #selector(composeFocusChanged), name: name, object: card.field)
        }
        // What was typed and dropped is not on the program's line: the keyboard's shadow of that
        // line must not delete for it.
        stream.onInputDropped = { [weak self] in self?.term.sentInputDropped() }
    }

    /// Compose's field has the keyboard.
    var composeHoldsKeyboard: Bool { keyBar.compose.field.isFirstResponder }

    /// The slot changed (a new host takes a pane's slot): the bar shows it as it is.
    func applyComposeSlot() {
        showDraft()
        if composeSlot.open { keyBar.compose.placeholder = composePlaceholder() }
        keyBar.composeOpen = composeSlot.open
        term.composeOpen = composeSlot.open
    }

    /// The draft as the slot has it. While the person types, the field has it already. Its files
    /// go on their way where they can.
    func showDraft() {
        keyBar.compose.capsule = files?.drafts.capsule(for: composeSlot.draft.files)
        keyBar.compose.show(text: composeSlot.text)
        showsMessages()
        keyBar.compose.maybeTyped = composeSlot.draft.maybeTyped == true
        keyBar.hasDraft = composeSlot.hasDraft
        if !isAhead { files?.drafts.poke() }
    }

    /// ↑ is off while a message can't go: the pane closed, an early picture shows, the stream isn't live or
    /// catches up, or the computer isn't connected. It comes on again by itself, and sends nothing by
    /// itself. Send asks the same (`sendCompose`).
    func composeWaits() {
        keyBar.compose.waiting = paneClosed ? Messages.thisPaneClosed
            : showsPicture || !isCurrent() || !inputStamp().connected ? Self.reconnectingText : nil
        // Nothing tells the host of that one's end.
        guard stream.isLive, !stream.isFenced, !stream.isCurrent, composeLooksAgain != stream.fenceCount else { return }
        composeLooksAgain = stream.fenceCount
        stream.whenCurrent { [weak self] in self?.composeWaits() }
    }

    /// A tap on the capsule of the draft's files.
    private func tapFiles(_ tap: DraftCapsule.Tap) {
        guard let files else { return }
        let slot = composeSlot
        func file(_ id: UUID) -> DraftFile? { slot.draft.files.first { $0.id == id } }
        switch tap {
        case .tryAgain: files.drafts.tryAgain()
        case .cellular: files.drafts.allowCellular()
        case .insert(let id): if let f = file(id) { files.insert(f, of: slot) }
        case .location(let id):
            guard let f = file(id) else { return }
            TerminalPrompt.ask(over: self, title: "Couldn't remove location. Send anyway?",
                               message: "\(f.name) would go with its location and other details.",
                               confirm: "Send Anyway") { yes in
                if yes { slot.change(file: id) { $0.locationKept = false } }
            }
        }
    }

    /// Adds to the end of the message (`ComposeIntake`), in place: undo goes on, and what an
    /// input method was composing is kept as it stands. The cursor goes to the end.
    func composeAppend(_ suffix: String) {
        guard !suffix.isEmpty else { return }
        let field = keyBar.compose.field
        if field.markedTextRange != nil { field.unmarkText() }
        let whole = field.text + suffix
        if let end = field.textRange(from: field.endOfDocument, to: field.endOfDocument) { field.replace(end, withText: suffix) }
        // The text is what counts, should the field have made something else of it.
        if field.text != whole { field.text = whole }
        field.selectedRange = NSRange(location: (whole as NSString).length, length: 0)
        field.scrollRangeToVisible(field.selectedRange)
        keyBar.compose.textViewDidChange(field)
        keyBar.fitCompose()
    }

    /// Compose is open with its field in the keyboard, whether or not the keyboard was up. False
    /// where the pane can't take the keyboard now: compose is open all the same, and its field
    /// has the keyboard when the pane does.
    func showCompose() -> Bool {
        onFocus?()
        if !composeSlot.open {
            composeSlot.open = true
            applyComposeSlot()
            keyBar.layoutIfNeeded()
        }
        guard window != nil, isActive, !covered, !underSplash else { return false }
        showKeyboard()
        return true
    }

    /// The longest selection Reply quotes, in bytes.
    nonisolated static let quoteLimit = 64 * 1024

    /// Reply: the selection as it is at the tap, as a quote at the end of the draft, with the
    /// cursor under it. Read and cleaned off the main thread: Select All takes the whole
    /// history. The selection stays where nothing was quoted, and nothing is quoted where it
    /// changed meanwhile.
    @discardableResult
    func quoteSelection() -> Task<Void, Never> {
        let core = term.core, serial = core.selectionSerial.load(ordering: .relaxed)
        // Not known where the selection starts above what is in view.
        let start = core.selectionExtent.flatMap { $0.startClipped ? nil : $0.rectangle ? 0 : $0.startCol }
        return Task { [weak self] in
            let (tooLong, quote) = await Task.detached(priority: .userInitiated) { () -> (Bool, String?) in
                guard let raw = core.selectedText else { return (false, nil) }
                guard raw.utf8.count <= Self.quoteLimit else { return (true, nil) }
                return (false, QuoteCleaner.clean(raw, startColumn: start))
            }.value
            guard let self, self.term.core === core, self.term.hasActiveSelection,
                  core.selectionSerial.load(ordering: .relaxed) == serial else { return }
            if tooLong { return Notice.shared.show("That's too much to quote. Select less.", style: .neutral) }
            guard let quote else { return Notice.shared.show("Nothing to quote in this selection.", style: .neutral) }
            self.clearSelection()
            self.onQuote?(quote)
        }
    }

    /// ✎.
    func toggleCompose() {
        composeSlot.open ? closeCompose() : openCompose()
    }

    /// Opens compose for this pane and gives its field the keyboard.
    func openCompose() {
        guard !covered, !composeSlot.open else { return }
        composeSlot.takeUnsent()
        composeSlot.open = true
        applyComposeSlot()
        keyBar.layoutIfNeeded()
        focusCompose()
    }

    /// Closes compose; the terminal takes the keyboard back from the field, in the same key
    /// bar, so the keyboard stays. The draft stays for the next time.
    func closeCompose() {
        guard composeSlot.open else { return }
        composeSlot.open = false
        keyBar.cancelWhenInWindow()
        yieldComposeToTerminal()
        keyBar.composeOpen = false
        term.composeOpen = false
        keyBar.compose.field.inputAccessoryView = nil
    }

    /// The field takes the keyboard from the terminal inside the key bar on screen, as find's
    /// accessory field does: the terminal's input view, the key bar as its accessory, and the
    /// key bar stays the terminal's accessory for whatever gives the terminal the keyboard next.
    func focusCompose() {
        guard composeSlot.open, !composeHoldsKeyboard, !covered, !underSplash, isActive, term.isFirstResponder, !keyboardQuiet,
              term.inputAccessoryView === keyBar, keyBar.window != nil else { return }
        keyBar.compose.placeholder = composePlaceholder()
        let field = keyBar.compose.field
        field.inputView = term.inputView
        field.inputAccessoryView = keyBar
        _ = field.becomeFirstResponder()
        refreshBarHidesKeyboard()
    }

    /// The terminal took the keyboard while compose is open: the field takes it once the key
    /// bar is in the keyboard's window.
    func refocusComposeSoon() {
        guard composeSlot.open, !keyboardQuiet else { return }
        keyBar.whenInWindow { [weak self] in self?.focusCompose() }
    }

    /// The terminal takes the keyboard back from compose's field, at once and with the same
    /// input views: nothing on screen moves. Every path that puts the keyboard away or hands it
    /// on (the hide key, a cover, a pane switch, find) starts here and then deals with the
    /// terminal as it always did; the field gets the keyboard back when the terminal next does.
    func yieldComposeToTerminal() {
        guard composeHoldsKeyboard else { return }
        composeYielding = true
        defer { composeYielding = false }
        setKeyboardQuiet(false)
        if !term.becomeFirstResponder() { _ = keyBar.compose.field.resignFirstResponder() }
    }

    @objc private func composeFocusChanged() { refreshBarHidesKeyboard() }

    /// "Message Claude Code ~/pteron".
    func composePlaceholder() -> String {
        let c = composeContext?()
        return ComposePlaceholder.text(agent: c?.agent, program: c?.program, pwd: c?.pwd)
    }

    /// Send: the whole message as the program takes a paste (bracketed when it asked for it),
    /// then Return as a write of its own, through the one input queue and behind the catch-up
    /// fence. A multi-line message to a program that takes no bracketed paste would run each
    /// line, so it is asked about first, as such a paste is (`PasteConfirmation`). It is on disk
    /// before it goes (`ComposeSlot.secure`), and the pane takes no key meanwhile. Once it went,
    /// compose closes as ✎ closes it: the terminal takes the keyboard, which stays up.
    func sendCompose() {
        // Before the message is touched: a composition goes on in a draft that stays.
        composeWaits()
        guard keyBar.compose.waiting == nil else {
            return Self.refused(composeSlot.draft, paneClosed ? Messages.thisPaneClosed : Messages.stillReconnecting)
        }
        let field = keyBar.compose.field
        // An input method's composition is part of the message as it stands.
        if field.markedTextRange != nil { field.unmarkText() }
        composeSlot.text = field.text
        let draft = composeSlot.draft
        guard !draft.isEmpty, !covered, !underSplash, !term.saving else { return }
        // Its files are on the computer, now and not only when ↑ was drawn.
        guard draft.files.isEmpty || files?.drafts.isReady(draft.files) == true else { return showDraft() }
        // What the person sees as they tap.
        let stamp = stampNow(), seen = stamp.program
        let note = SentNote(draft.text, messages, bracketedPaste: term.core.input.modes.bracketedPaste)
        guard let text = files?.message(draft) ?? (draft.files.isEmpty ? draft.text : nil) else { return }
        let decision = draft.files.isEmpty ? nil : files?.insertDecision
        // Why it can't go to what is in front now; nil while it can.
        let refusal: @MainActor () -> String? = { [weak self] in
            guard let self else { return Messages.otherProgram }
            // Text for one agent goes to that one, whoever was in front at the tap.
            if let agent = draft.recipient, self.composeAgent?() != agent {
                return self.files?.server.agentStatesKnown == false ? Messages.stillReconnecting : Messages.agentGone
            }
            guard let files = self.files, let seen else { return nil }
            if let why = files.refusal(seen, withFiles: decision != nil) { return why }
            // The same program may take text in another way by now: the paths would be in the wrong form.
            return decision != nil && files.insertDecision != decision ? Messages.otherProgram : nil
        }
        if let why = refusal() { return Self.refused(draft, why) }
        // Whether the person is asked about its lines, each of which a shell would run.
        let asks = term.pasteNeedsConfirmation(text)
        let deliver: @MainActor () -> Void = { [weak self] in
            // What was added while the question was up was not part of the answer.
            guard let self, self.composeSlot.draft == draft else { return }
            // Nor was another program or screen.
            if let why = refusal() ?? self.changed(since: stamp) { return Self.refused(draft, why) }
            guard draft.files.isEmpty || self.files?.drafts.isReady(draft.files) == true else { return self.showDraft() }
            // The slot outlives the pane's view, and so does what has to be said.
            let slot = self.composeSlot, message = slot.startSend(), shown = self.window != nil
            /// Nothing of it leaves: it is a draft again.
            let stays: @MainActor (String?) -> Void = { [weak self] why in
                if slot.sendEnded(message, .unsent) { self?.composeCameBack(in: slot) }
                if let why { Self.refused(draft, why) }
            }
            let write: @MainActor (Bool) -> Void = { [weak self] saved in
                guard saved else { return stays(Messages.messageNotSaved) }
                guard let self, self.composeSlot === slot, self.window != nil || !shown else {
                    return stays(Messages.paneChanged)
                }
                if let why = refusal() ?? self.changed(since: stamp) {
                    // An earlier message arrived in part meanwhile: its warning stays on screen.
                    return stays(self.inputStamp().lostInput(since: stamp.input) ? nil : why)
                }
                guard draft.files.isEmpty || self.files?.drafts.isReady(draft.files) == true else { return stays(nil) }
                let bracketed = self.term.bracketedPaste
                guard asks || !GhosttyInputMirror.pasteNeedsConfirmation(text, bracketed: bracketed) else { return stays(Messages.paneChanged) }
                let bytes = self.term.messageBytes(text, bracketed: bracketed)
                guard !bytes.isEmpty else { return stays(nil) }
                self.keyBar.consumedModifiers()
                // Before the write, which may say at once that it dropped it. Not over what was typed
                // since the tap.
                if slot.draft.isEmpty { self.closeCompose() }
                // It may wait behind other input or the fence: asked again as it leaves.
                let turned = TurnedDown()
                self.composeWrite(bytes, [0x0d], { [weak self] in
                    turned.why = refusal() ?? self?.overtaken(stamp)
                    guard turned.why == nil else { return false }
                    note.leaves(bracketedPaste: self?.term.bracketedPaste == true)
                    return true
                }, { [weak self] delivery in
                    note.ended(delivery)
                    if slot.sendEnded(message, delivery) { self?.composeCameBack(in: slot) }
                    switch delivery {
                    case .unknown: Notice.shared.show(slot.dropped ? Messages.sentUnknown : Messages.messageUnknown)
                    case .partial: Notice.shared.show(slot.dropped ? Messages.sentPartly : Messages.messagePartly)
                    case .unsent: if let why = turned.why { Self.refused(draft, why) }
                    case .delivered, .refused: break
                    }
                })
                slot.takeUnsent()
                self.used()
            }
            guard slot.kept else { return write(true) }
            // What else would type here (a reply from a notification) waits behind it, or doesn't go.
            let expected = self.stream.control.inputActivity.expect(in: self.stream.blockID)
            self.term.saving = true
            Task { [weak self] in
                let saved = await slot.secure()
                self?.term.saving = false
                write(saved)
                expected.end()
            }
        }
        let answer: @MainActor (Bool) -> Void = { yes in if yes { deliver() } }
        if !draft.files.isEmpty, case .ask(let program)? = decision, !asks {
            // Paths into a program that didn't ask for text, as Insert Path asks.
            return TerminalPrompt.ask(over: self, title: PathInsert.question(program: program), message: text,
                                      confirm: "Insert", answer: answer)
        }
        guard asks else { return deliver() }
        if let confirmPaste {
            confirmPaste(text, answer)
        } else {
            TerminalPrompt.ask(over: self, title: PasteConfirmation.title(text), message: PasteConfirmation.message(text),
                               confirm: "Paste", answer: answer)
        }
    }

    /// Says why a draft didn't go. It is still in the field; text for an agent that is gone can be
    /// copied from the notice too.
    private static func refused(_ draft: ComposeDraft, _ why: String) {
        Notice.shared.show(why, style: .neutral, action: draft.recipient == nil ? nil : .copy(draft.text))
    }

    /// A message that never left is the slot's draft again: compose opens with it (the send
    /// closed it).
    private func composeCameBack(in slot: ComposeSlot) {
        guard slot === composeSlot, !slot.open else { return }
        if covered {
            // Open under the cover; the field takes the keyboard when the terminal next does.
            slot.open = true
            applyComposeSlot()
        } else {
            openCompose()
        }
    }
}
