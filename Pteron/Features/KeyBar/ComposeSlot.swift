import Foundation
import RexKit

/// One pane's compose: whether it is open, and the draft. `ComposeSlots` keeps one per pane, so
/// a draft outlives a parked or evicted host and goes with the pane's session or computer.
@MainActor
final class ComposeSlot {
    var open = false {
        didSet {
            dropDelivered()
            noteSeen()
        }
    }
    /// The pane is the one in front, with nothing over it. Set by its host. `open` alone may be for the
    /// next visit.
    var onScreen = false {
        didSet { noteSeen() }
    }
    private func noteSeen() { if open, onScreen { opened = draft.id } }
    /// The draft Compose last showed on screen: the person has seen that one.
    private var opened: UUID? {
        didSet { if opened != oldValue { table?.opened?() } }
    }
    var draft = ComposeDraft() {
        didSet {
            guard draft != oldValue else { return }
            noteSeen()
            changed()
        }
    }
    /// Messages that never left, oldest first, while the draft holds something newer: each comes
    /// back into it once it is empty (`takeUnsent`), so none replaces another.
    private(set) var unsent: [ComposeDraft] = [] {
        didSet { if unsent != oldValue { changed() } }
    }
    /// Replies from notifications, on their way.
    private var waiting: [ComposeDraft] = [] {
        didSet { if waiting != oldValue { table?.changed(self) } }
    }
    /// Messages sent from here, until it is known what became of them. Not in the draft any more, but
    /// on disk, as ones that may be in the pane already: the app may end at any moment.
    private var sending: [ComposeDraft] = [] {
        didSet { if sending != oldValue { table?.changed(self) } }
    }
    /// The pane, its session or its computer is gone, and this with it: nothing comes back here.
    fileprivate(set) var dropped = false
    /// The comments on the changes in the pane's folder: with the slot, so they go where it goes.
    let review = ChangesReview()
    /// What was shared from another app, on its way into the draft: not shown and not to be sent
    /// until it is on disk (`ComposeIntake.addShared`). There it is a draft of its own.
    private var arriving: [ComposeDraft] = [] {
        didSet { if arriving != oldValue { table?.changed(self) } }
    }
    /// Shows the draft where the pane is on screen. Set by its host.
    var shown: (() -> Void)?
    fileprivate weak var table: ComposeSlots?
    /// Its drafts and their files are kept on disk. The sample computer's never are.
    fileprivate(set) var kept = false
    /// The message the pane's agent was started with and has taken (`PendingTasks`), until its
    /// copy here is dropped.
    private var delivered: String?

    /// The draft's text, as typed or added.
    var text: String {
        get { draft.text }
        set {
            guard newValue != draft.text else { return }
            var next = draft
            // Another draft than the one that was emptied by hand.
            if draft.isEmpty { next = draft.next }
            next.text = newValue
            next.edited = Date()
            if newValue.isEmpty { next.recipient = nil }
            if next.isEmpty { next.maybeTyped = nil }
            draft = next
        }
    }

    /// The folder the files are in, each in one of its own named by its id.
    var folder = FileStaging.outgoing

    func url(of file: DraftFile) -> URL {
        folder.appendingPathComponent(file.id.uuidString, isDirectory: true).appendingPathComponent(file.name)
    }

    /// Changes one of the draft's files. False when it isn't in the draft any more.
    @discardableResult
    func change(file id: UUID, _ body: (inout DraftFile) -> Void) -> Bool {
        guard let i = draft.files.firstIndex(where: { $0.id == id }) else { return false }
        body(&draft.files[i])
        return true
    }

    func remove(file id: UUID) {
        var next = draft
        next.files.removeAll { $0.id == id }
        if next.isEmpty { next.maybeTyped = nil }
        draft = next
    }

    /// Every file it still needs, those of messages on their way too.
    var files: [DraftFile] { draft.files + (unsent + waiting + sending + arriving).flatMap(\.files) }

    /// Something shared is to be written to disk, and then `arrived`.
    func arrive(_ shared: ComposeDraft) { arriving.append(shared) }

    /// It is part of the draft now, or goes nowhere.
    func arrived(_ shared: ComposeDraft) { arriving.removeAll { $0.id == shared.id } }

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

    /// The draft goes out as `message`, once `secure` says that it is on disk. `sendEnded` says what
    /// became of it.
    func startSend() -> ComposeDraft {
        let message = draft
        sending.append(message)
        draft = ComposeDraft()
        return message
    }

    /// Whether what is sent from here is on disk now, as one that may be in the pane already. Where
    /// nothing is kept there is nothing to wait for.
    func secure() async -> Bool {
        guard kept, let secure = table?.secure else { return true }
        return await secure()
    }

    /// A reply from a notification goes out beside the draft. It stays on disk as unsent until it
    /// is known to be sent: until then nothing else holds the person's words.
    func startReply(_ message: ComposeDraft) { waiting.append(message) }

    /// Not known to be sent, it is a draft again, under its own id, and one that was never typed is
    /// like any other.
    func replyEnded(_ message: ComposeDraft, _ end: SavedReply.End, for agent: FrontProgram? = nil) {
        waiting.removeAll { $0.id == message.id }
        guard end != .sent else { return }
        var back = message
        back.recipient = agent
        if end == .kept { back.maybeTyped = nil }
        putBack(back)
    }

    /// One of the draft's files goes by itself (`PaneFiles.insert`), as a message of its own with
    /// the same fate (`sendEnded`). Nil when it isn't in the draft any more.
    func startSend(file id: UUID) -> ComposeDraft? {
        guard let file = draft.files.first(where: { $0.id == id }) else { return nil }
        var message = ComposeDraft()
        message.files = [file]
        message.edited = Date()
        message.maybeTyped = draft.maybeTyped
        sending.append(message)
        remove(file: id)
        return message
    }

    /// What became of a message sent from here. One of which nothing arrived comes back (true: into
    /// the draft). One that may have arrived, or did in part, comes back too, and says so in Compose
    /// (`ComposeDraft.maybeTyped`); false, as Compose doesn't open for it. `joins`: a file that went by
    /// itself is one of the draft's files again, unless only one of the two may be in the pane.
    func sendEnded(_ message: ComposeDraft, _ delivery: TerminalStream.Delivery, joins: Bool = false) -> Bool {
        // Last: its files are needed until they are the draft's again.
        defer { sending.removeAll { $0.id == message.id } }
        guard !dropped else { return false }
        var back = message
        switch delivery {
        case .delivered: return false
        case .unknown, .partial:
            back.maybeTyped = true
            putBack(back)
            return false
        case .unsent, .refused:
            guard joins, !draft.isEmpty, draft.maybeTyped == back.maybeTyped else { return putBack(back) }
            draft.files += back.files
            return true
        }
    }

    /// The draft is empty and the person is not writing: what waited behind it longest comes back.
    func takeUnsent() {
        guard draft.isEmpty, let first = unsent.first else { return }
        draft = first
        unsent.removeFirst()
    }

    /// The agent has `message`: its copy goes, so it isn't sent a second time. Not while compose
    /// is open, and never once it was edited or given a file.
    func wasDelivered(_ message: String) {
        delivered = message
        dropDelivered()
    }

    private func dropDelivered() {
        guard !open, let message = delivered else { return }
        delivered = nil
        if text == message, draft.files.isEmpty { draft = ComposeDraft() }
    }

    /// What waits here for the person, the draft first.
    fileprivate var drafts: [ComposeDraft] { ([draft] + unsent + waiting + arriving).filter { !$0.isEmpty } }

    /// What goes to disk. Read by another launch, a message on its way may have arrived.
    fileprivate var saved: [ComposeDraft] {
        drafts + sending.map {
            var message = $0
            message.maybeTyped = true
            return message
        }
    }

    /// Those of the drafts the person hasn't seen in Compose.
    fileprivate var unopened: Set<UUID> { Set(drafts.map(\.id).filter { $0 != opened }) }

    /// Those of `replies` the person hasn't seen, and whether one is still on its way.
    fileprivate func unseen(_ replies: Set<UUID>) -> (ended: [ComposeDraft], onItsWay: Bool) {
        (([draft] + unsent).filter { !$0.isEmpty && replies.contains($0.id) && $0.id != opened },
         waiting.contains { replies.contains($0.id) })
    }

    fileprivate func remove(_ gone: Set<UUID>) {
        unsent.removeAll { gone.contains($0.id) }
        guard gone.contains(draft.id) else { return }
        draft = draft.next
        takeUnsent()
    }

    private func changed() {
        shown?()
        table?.changed(self)
    }
}

/// The panes' compose slots, by pane. Owned by `ComposeIntake`.
@MainActor
final class ComposeSlots {
    private var slots: [TerminalHostPool.Key: ComposeSlot] = [:]
    /// Where the copies of kept drafts are. Any other's are in the temporary folder.
    private let folder: URL
    /// Drafts are kept on disk.
    private let keeps: Bool

    /// `keptIn` nil: none is kept.
    init(keptIn folder: URL? = nil) {
        self.folder = folder ?? FileStaging.outgoing
        keeps = folder != nil
    }

    /// Every file a draft or a message on its way still needs.
    var files: [DraftFile] { slots.values.flatMap(\.files) }

    /// Those of the drafts that are kept on disk, or of the others.
    func files(kept: Bool) -> [DraftFile] { slots.values.filter { $0.kept == kept }.flatMap(\.files) }

    /// The copies made for drafts that haven't been removed, from the moment a draft names them.
    private var copies: Set<UUID> = []
    /// Of the drafts that aren't kept, each with its own folder.
    private var temporary: [UUID: URL] = [:]

    /// Copies of kept drafts that nothing needs any more. They go once the drafts on disk don't
    /// name them either; then `removed` is told.
    var unneeded: Set<UUID> { copies.isEmpty ? [] : copies.subtracting(files.map(\.id)) }

    func removed(_ gone: Set<UUID>) { copies.subtract(gone) }

    /// A slot's draft, or what is on its way from it, changed.
    fileprivate func changed(_ slot: ComposeSlot) {
        for f in slot.files {
            if slot.kept { copies.insert(f.id) } else { temporary[f.id] = slot.folder.appendingPathComponent(f.id.uuidString) }
        }
        if slot.kept { changed?() } else { removeTemporary() }
    }

    /// Nothing on disk names these, so what isn't needed goes at once.
    private func removeTemporary() {
        guard !temporary.isEmpty else { return }
        let needed = Set(files.map(\.id))
        for (id, folder) in temporary where !needed.contains(id) {
            try? FileManager.default.removeItem(at: folder)
            temporary[id] = nil
        }
    }

    /// A draft, or where it belongs, changed.
    var changed: (() -> Void)?
    /// Writes what isn't on disk yet, and says whether all is (`ComposeIntake.secure`).
    var secure: (@MainActor () async -> Bool)?
    /// Compose showed a draft on screen.
    var opened: (() -> Void)?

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
        s.table = self
        s.kept = keeps && !SampleComputer.isSample(key.server)
        s.folder = s.kept ? folder : FileStaging.outgoing
        s.review.changed = { [weak self, weak s] in if let s { self?.changed(s) } }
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
    /// `replies`: drafts from notifications. Those the person hasn't seen outlast their pane, and are
    /// returned once it is gone (`remove`).
    @discardableResult
    func keep(servers: Set<UUID>, replies: Set<UUID> = [], place: (UUID) -> Place?) -> [ComposeDraft] {
        var lost: [ComposeDraft] = []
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
            } else if now.whole {
                let unseen = slots[key]?.unseen(replies) ?? (ended: [], onItsWay: false)
                lost += unseen.ended
                if unseen.ended.isEmpty, !unseen.onItsWay, !now.sessions.contains(key.session) { drop(key) }
            }
        }
        return lost
    }

    func remove(_ drafts: Set<UUID>) {
        for slot in slots.values { slot.remove(drafts) }
    }

    private func drop(_ key: TerminalHostPool.Key) {
        guard let slot = slots.removeValue(forKey: key) else { return }
        slot.dropped = true
        removeTemporary()
        changed?()
    }

    /// A pane's tab moved to another session: its slot, and the draft in it, go along.
    func rekey(_ old: TerminalHostPool.Key, to new: TerminalHostPool.Key) {
        guard old != new, let s = slots.removeValue(forKey: old) else { return }
        slots[new] = s
        changed?()
    }

    /// The drafts of a computer's panes that Compose hasn't shown on screen.
    func unopened(server: UUID) -> Set<UUID> {
        slots.reduce(into: []) { if $1.key.server == server { $0.formUnion($1.value.unopened) } }
    }

    var ids: Set<UUID> { Set(slots.values.flatMap(\.drafts).map(\.id)) }

    /// The drafts and the comments to keep on disk. The sample computer's never are.
    var saved: [SavedDrafts.Entry] {
        slots.compactMap { key, slot in
            guard slot.kept else { return nil }
            let drafts = slot.saved, review = slot.review.saved
            guard !drafts.isEmpty || review != nil else { return nil }
            return .init(server: key.server, session: key.session, block: key.block, drafts: drafts, review: review)
        }
    }

    /// The drafts read from disk. What was typed in a pane meanwhile stays, with its saved ones
    /// behind it.
    func restore(_ entries: [SavedDrafts.Entry]) {
        for e in entries {
            let slot = slot(for: .init(server: e.server, session: e.session, block: e.block))
            for draft in e.drafts { slot.putBack(draft) }
            if let review = e.review { slot.review.restore(review) }
        }
    }
}
