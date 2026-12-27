import Foundation
import RexKit

/// One pane's compose: whether it is open, and the draft. `ComposeSlots` keeps one per pane, so
/// a draft outlives a parked or evicted host and goes with the pane's session or computer.
@MainActor
final class ComposeSlot {
    var open = false { didSet { dropDelivered() } }
    var draft = ComposeDraft() {
        didSet { if draft != oldValue { changed() } }
    }
    /// Messages that never left, oldest first, while the draft holds something newer: each comes
    /// back into it once it is empty (`takeUnsent`), so none replaces another.
    private(set) var unsent: [ComposeDraft] = [] {
        didSet { if unsent != oldValue { changed() } }
    }
    /// Messages that were sent and wait to leave (behind other input, or for a connection).
    private var waiting: [ComposeDraft] = [] {
        didSet { if waiting != oldValue { owner?.changed?() } }
    }
    /// Shows the draft where the pane is on screen. Set by its host.
    var shown: (() -> Void)?
    /// Who keeps it on disk; nil for the sample computer's, which are not kept.
    fileprivate weak var owner: ComposeSlots?
    /// The message the pane's agent was started with and has taken (`PendingTasks`), until its
    /// copy here is dropped.
    private var delivered: String?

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

    /// A message that never left, or a draft read from disk. Into an empty draft at once: true.
    /// Else it waits.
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

    /// The draft goes out as `message`; `sendLeaves` and `sendEnded` say how it goes on.
    func startSend() -> ComposeDraft {
        let message = draft
        waiting.append(message)
        draft = ComposeDraft()
        return message
    }

    /// A message written elsewhere (`ReplySender`) goes out beside the draft, with the same fate.
    func startSend(_ message: ComposeDraft) { waiting.append(message) }

    /// Whether `id` is still to be sent from here.
    func holds(_ id: UUID) -> Bool { saved.contains { $0.id == id } }

    /// The first byte of `message` is about to leave. From here on it may have been sent, so it
    /// is neither in memory nor offered from disk any more (`DraftStore.leaves`).
    func sendLeaves(_ message: ComposeDraft) {
        owner?.leaves?(message.id)
        waiting.removeAll { $0.id == message.id }
    }

    /// What became of a message sent from here. Only one of which nothing arrived comes back
    /// (true: into the draft), as a new draft: the old one may be marked as sent on disk.
    @discardableResult
    func sendEnded(_ message: ComposeDraft, _ delivery: TerminalStream.Delivery) -> Bool {
        owner?.ended?(message.id)
        waiting.removeAll { $0.id == message.id }
        switch delivery {
        case .delivered, .unknown, .partial: return false
        case .unsent, .refused:
            var back = message
            back.id = UUID()
            return putBack(back)
        }
    }

    /// The draft is empty and the person is not writing: what waited behind it longest comes back.
    func takeUnsent() {
        guard draft.isEmpty, !unsent.isEmpty else { return }
        draft = unsent.removeFirst()
    }

    /// The agent has `message`: its copy goes, so it isn't sent a second time. Not while compose
    /// is open, and never once it was edited.
    func wasDelivered(_ message: String) {
        delivered = message
        dropDelivered()
    }

    private func dropDelivered() {
        guard !open, let message = delivered else { return }
        delivered = nil
        if text == message { draft = ComposeDraft() }
    }

    /// What goes to disk, the draft first. A message that waits to leave is still unsent there.
    fileprivate var saved: [ComposeDraft] { ([draft] + unsent + waiting).filter { !$0.isEmpty } }

    private func changed() {
        shown?()
        owner?.changed?()
    }
}

/// The panes' compose slots, by pane. Owned by `ComposeIntake`.
@MainActor
final class ComposeSlots {
    private var slots: [TerminalHostPool.Key: ComposeSlot] = [:]
    /// A draft, or where it belongs, changed.
    var changed: (() -> Void)?
    /// A message of a kept draft is about to leave, and what became of it is known.
    var leaves: ((UUID) -> Void)?
    var ended: ((UUID) -> Void)?

    var count: Int { slots.count }

    /// The pane's slot, made on first use. A pane keeps its id when its tab moves, so a draft of
    /// another session's pane with this id is this pane's, moved while nobody looked: there is
    /// never more than one slot for a pane.
    func slot(for key: TerminalHostPool.Key) -> ComposeSlot {
        if let s = slots[key] { return s }
        if let old = slots.keys.first(where: { $0.server == key.server && $0.block == key.block }) {
            rekey(old, to: key)
            if let s = slots[key] { return s }
        }
        let s = ComposeSlot()
        if !SampleComputer.isSample(key.server) { s.owner = self }
        slots[key] = s
        return s
    }

    /// What is known of a computer whose sessions have been read.
    struct Place {
        var sessions: Set<String>
        /// Every session's panes were read too, so a pane in none of them is gone.
        var whole: Bool
        /// The session that holds a pane now.
        var session: (_ block: String) -> String?
    }

    /// Lets the drafts go whose computer was removed or whose session closed, and moves those
    /// whose tab changed sessions. `place` is nil for a computer that isn't connected and read:
    /// what it holds is not known, so nothing of it goes. An empty list says no more than none.
    func keep(servers: Set<UUID>, place: (UUID) -> Place?) {
        for key in Array(slots.keys) {
            guard servers.contains(key.server) else {
                drop(key)
                continue
            }
            guard let now = place(key.server), !now.sessions.isEmpty else { continue }
            if let session = now.session(key.block) {
                var new = key
                new.session = session
                rekey(key, to: new)
            } else if now.whole, !now.sessions.contains(key.session) {
                drop(key)
            }
        }
    }

    private func drop(_ key: TerminalHostPool.Key) {
        guard slots.removeValue(forKey: key) != nil else { return }
        changed?()
    }

    /// A pane's tab moved to another session: its slot, and the draft in it, go along.
    func rekey(_ old: TerminalHostPool.Key, to new: TerminalHostPool.Key) {
        guard old != new, let s = slots.removeValue(forKey: old) else { return }
        slots[new] = s
        changed?()
    }

    func panesWithDrafts(server: UUID) -> Set<String> {
        Set(slots.filter { $0.key.server == server && !$0.value.saved.isEmpty }.map(\.key.block))
    }

    /// The drafts to keep on disk. The sample computer's never are.
    var saved: [SavedDrafts.Entry] {
        slots.compactMap { key, slot in
            let drafts = slot.saved
            guard !drafts.isEmpty, !SampleComputer.isSample(key.server) else { return nil }
            return .init(server: key.server, session: key.session, block: key.block, drafts: drafts)
        }
    }

    /// The drafts read from disk. What was typed in a pane meanwhile stays, with its saved ones
    /// behind it.
    func restore(_ entries: [SavedDrafts.Entry]) {
        for e in entries {
            let slot = slot(for: .init(server: e.server, session: e.session, block: e.block))
            for draft in e.drafts { slot.putBack(draft) }
        }
    }
}
