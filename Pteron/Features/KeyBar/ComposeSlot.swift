import Foundation
import RexKit

/// One pane's compose: whether it is open, and the draft. `ComposeSlots` keeps one per pane, so
/// a draft outlives a parked or evicted host and goes with the pane's session or computer.
@MainActor
final class ComposeSlot {
    var open = false
    var draft = ComposeDraft() {
        didSet { if draft != oldValue { changed() } }
    }
    /// Messages that never left, while the draft holds something newer: they come back into it
    /// once it is empty (`takeUnsent`), so neither replaces the other.
    private(set) var unsent = ComposeDraft() {
        didSet { if unsent != oldValue { changed() } }
    }
    /// Shows the draft where the pane is on screen. Set by its host.
    var shown: (() -> Void)?

    /// The draft's text, as typed or added.
    var text: String {
        get { draft.text }
        set {
            guard newValue != draft.text else { return }
            var next = draft
            next.text = newValue
            next.edited = Date()
            draft = next
        }
    }

    /// Something waits to be sent.
    var hasDraft: Bool { !draft.isEmpty || !unsent.isEmpty }

    /// A message that was sent and never left, or a draft this slot didn't know of. Into an empty
    /// draft at once: true. Else it waits.
    @discardableResult
    func putBack(_ message: ComposeDraft) -> Bool {
        guard !message.isEmpty else { return false }
        guard draft.isEmpty else {
            unsent.append(message)
            return false
        }
        draft = message
        return true
    }

    /// What became of a message sent from here. One that never left comes back (true: into the
    /// draft). With an answer lost on the way nobody knows, and the pane's notice says to look.
    func sendEnded(_ message: ComposeDraft, _ delivery: TerminalStream.Delivery) -> Bool {
        switch delivery {
        case .delivered, .unknown: false
        case .unsent, .refused: putBack(message)
        }
    }

    /// The draft is empty and the person is not writing: what waited behind it comes back.
    func takeUnsent() {
        guard draft.isEmpty, !unsent.isEmpty else { return }
        let back = unsent
        unsent = ComposeDraft()
        draft = back
    }

    private func changed() {
        shown?()
    }
}

/// The panes' compose slots, by pane. Owned by `ComposeIntake`.
@MainActor
final class ComposeSlots {
    private var slots: [TerminalHostPool.Key: ComposeSlot] = [:]

    /// The pane's slot, made on first use.
    func slot(for key: TerminalHostPool.Key) -> ComposeSlot {
        if let s = slots[key] { return s }
        let s = ComposeSlot()
        slots[key] = s
        return s
    }

    /// Lets go of the slots of panes that are gone: `gone` says which.
    func drop(where gone: (TerminalHostPool.Key) -> Bool) {
        slots = slots.filter { !gone($0.key) }
    }

    /// A pane's tab moved to another session: its slot, and the draft in it, go along. A slot
    /// the new place already has gives its draft over.
    func rekey(_ old: TerminalHostPool.Key, to new: TerminalHostPool.Key) {
        guard old != new, let s = slots.removeValue(forKey: old) else { return }
        if let other = slots[new] {
            s.putBack(other.draft)
            s.putBack(other.unsent)
        }
        slots[new] = s
    }

    var count: Int { slots.count }
}
