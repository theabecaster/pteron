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
    /// Messages on their way, until it is known what became of them. On disk they count as
    /// unsent: an app that ends meanwhile shows them again and never sends them again.
    private var sending: [ComposeDraft] = []
    /// Shows the draft where the pane is on screen. Set by its host.
    var shown: (() -> Void)?
    /// Told of every change, to save it. Set by `ComposeSlots`.
    fileprivate var toSave: (() -> Void)?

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

    /// The folder the files are in, each in one of its own named by its id.
    var folder = FileStaging.outgoing

    func url(of file: DraftFile) -> URL {
        folder.appendingPathComponent(file.id.uuidString, isDirectory: true).appendingPathComponent(file.name)
    }

    /// Changes one of the draft's files, if it is still in it.
    func change(file id: UUID, _ body: (inout DraftFile) -> Void) {
        guard let i = draft.files.firstIndex(where: { $0.id == id }) else { return }
        body(&draft.files[i])
    }

    func remove(file id: UUID) { draft.files.removeAll { $0.id == id } }

    /// Every file it still needs, those of messages on their way too.
    var files: [DraftFile] { draft.files + unsent.files + sending.flatMap(\.files) }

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

    /// The draft goes out as `message`; what became of it is told to `sendEnded`.
    func startSend() -> ComposeDraft {
        let message = draft
        sending.append(message)
        draft = ComposeDraft()
        return message
    }

    /// What became of a message sent from here. One that never left comes back (true: into the
    /// draft). With an answer lost on the way nobody knows, and the pane's notice says to look.
    func sendEnded(_ message: ComposeDraft, _ delivery: TerminalStream.Delivery) -> Bool {
        if let i = sending.firstIndex(of: message) { sending.remove(at: i) }
        defer { toSave?() }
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

    /// What waits behind the draft, as it goes to disk.
    fileprivate var behind: ComposeDraft {
        sending.reduce(into: unsent) { $0.append($1) }
    }

    private func changed() {
        shown?()
        toSave?()
    }
}

/// The panes' compose slots, by pane. Owned by `ComposeIntake`.
@MainActor
final class ComposeSlots {
    private var slots: [TerminalHostPool.Key: ComposeSlot] = [:]
    /// Where the drafts' files are.
    let folder: URL

    init(folder: URL = FileStaging.outgoing) { self.folder = folder }

    /// Every file a draft still needs.
    var files: [DraftFile] { slots.values.flatMap(\.files) }

    /// A draft, or where it belongs, changed.
    var changed: (() -> Void)?

    /// The pane's slot, made on first use. A pane keeps its id when its tab moves, so a draft of
    /// another session's pane with this id is this pane's, moved while nobody looked.
    func slot(for key: TerminalHostPool.Key) -> ComposeSlot {
        if let s = slots[key] { return s }
        if let old = slots.keys.first(where: { $0.server == key.server && $0.block == key.block }) {
            rekey(old, to: key)
            if let s = slots[key] { return s }
        }
        let s = ComposeSlot()
        s.folder = folder
        s.toSave = { [weak self] in self?.changed?() }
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
        guard let s = slots.removeValue(forKey: key) else { return }
        s.toSave = nil
        changed?()
    }

    /// A pane's tab moved to another session: its slot, and the draft in it, go along. A slot
    /// the new place already has gives its draft over.
    func rekey(_ old: TerminalHostPool.Key, to new: TerminalHostPool.Key) {
        guard old != new, let s = slots.removeValue(forKey: old) else { return }
        defer { changed?() }
        if let other = slots[new] {
            other.toSave = nil
            s.putBack(other.draft)
            s.putBack(other.unsent)
        }
        slots[new] = s
    }

    /// The drafts to keep on disk. The sample computer's never are.
    var saved: [SavedDrafts.Entry] {
        slots.compactMap { key, slot in
            let behind = slot.behind
            guard !slot.draft.isEmpty || !behind.isEmpty, !SampleComputer.isSample(key.server) else { return nil }
            return .init(server: key.server, session: key.session, block: key.block, draft: slot.draft, unsent: behind)
        }
    }

    /// The drafts read from disk. What a pane got meanwhile stays, with its saved one behind it.
    func restore(_ entries: [SavedDrafts.Entry]) {
        for e in entries {
            let slot = slot(for: .init(server: e.server, session: e.session, block: e.block))
            slot.putBack(e.draft)
            slot.putBack(e.unsent)
        }
    }
}
