import Foundation

/// The one way into a pane's draft for anything but the person's own typing: a quoted reply and
/// whatever else hands text to an agent. It only adds, at the end, and never sends. Owned by
/// `AppModel`, so sources without a pane on screen reach it too. It also keeps the drafts on
/// disk (`DraftStore`), read once, when the app first shows, and adds nothing before that.
@MainActor
final class ComposeIntake {
    enum Show {
        /// The draft only.
        case quietly
        /// Compose opens with the keyboard, now or when the pane is on screen.
        case open
    }

    let slots: ComposeSlots
    /// The panes' terminals. Set by `AppModel`; without it a draft is added all the same.
    weak var pool: TerminalHostPool?
    /// Owes the pane the keyboard, in the window it is about to show in (`WindowPanes.owe`). Set by `AppModel`.
    var owe: (TerminalHostPool.Key) -> Void = { _ in }
    /// The app's computers, and what is known of each now. Set by `AppModel`.
    var places: () -> (servers: Set<UUID>, place: (UUID) -> ComposeSlots.Place?)? = { nil }

    private let store: DraftStore?
    private var loading: Task<Void, Never>?
    /// The app has shown since its launch. Until then a notice would be seen by nobody, and one
    /// that is due waits (`unsaid`).
    private var shown = false
    private var unsaid = false
    /// The drafts on disk were read, or none are kept.
    private var loaded: Bool
    /// What was handed over before that. It is added after: an item may be among those already
    /// taken, and what is saved comes first.
    private var early: [(item: DraftItem, key: TerminalHostPool.Key, show: Show)] = []
    /// The write that is due: `saveDelay` after a change, or a failed one's next try.
    private var saving: Task<Void, Never>?
    private var unsaved = false
    private var number = 0
    /// Messages whose fate is known since the last write: their marks go with the next one.
    private var ended: [UUID] = []
    /// How many writes failed in a row.
    private var failures = 0
    static let saveDelay: Duration = .milliseconds(500)
    /// When a failed write is tried again. After the last, the next change or return to the app is.
    private let retries: [Duration]
    /// Shows a notice.
    private let say: @MainActor (String) -> Void

    /// `store` nil keeps the drafts for as long as the app runs (tests and test launches).
    init(store: DraftStore? = nil, retries: [Duration] = [.seconds(2), .seconds(10), .seconds(60)],
         say: @escaping @MainActor (String) -> Void = { Notice.shared.show($0) }) {
        self.store = store
        self.retries = retries
        self.say = say
        loaded = store == nil
        slots = ComposeSlots(keptIn: store?.files)
        slots.changed = { [weak self] in self?.changed() }
        slots.leaves = { [weak self] message in
            // Without a mark the drafts on disk still offer it: written again soon.
            if self?.store?.leaves(message.id, files: message.files.flatMap { [$0.id, $0.original].compactMap(\.self) } + (message.joined ?? [])) == false { self?.changed() }
        }
        slots.ended = { [weak self] id in
            guard let self, self.store != nil else { return }
            self.ended.append(id)
            self.changed()
        }
        slots.opened = { [weak self] in self?.draftsChanged?() }
    }

    /// The items added last, newest last.
    private(set) var taken: [UUID] = []
    /// The same for the drafts that aren't kept: nothing on disk says that they were there.
    private var takenHere: [UUID] = []
    static let takenLimit = 64
    /// What was shared from other apps and is in a draft on disk while it is still in the App Group,
    /// by its id: written with that draft in one file. None of these is added again. A launch finds
    /// some where the app ended between the two; each stays until it is gone from there (`forget`).
    private(set) var received: Set<UUID> = []
    /// Files of drafts went, so there may be room for more, or drafts can be written again. Set by
    /// `ShareIntake`.
    var freed: (() -> Void)?

    /// Adds `item` to the pane's draft. An item it has already added changes nothing. False when
    /// its files don't fit or can't be read: then nothing was added, and they are still the
    /// caller's. A notice says why. Else they are the draft's, or gone.
    @discardableResult
    func add(_ item: DraftItem, to key: TerminalHostPool.Key, show: Show) -> Bool {
        guard loaded else {
            early.append((item, key, show))
            return true
        }
        let slot = slots.slot(for: key)
        if !taken.contains(item.id), !takenHere.contains(item.id) {
            let copies: [DraftFile]
            do { copies = try take(item.files, into: slot) } catch {
                Notice.shared.show(error.text, style: error.full ? .neutral : .error)
                return false
            }
            if slot.kept || store == nil {
                taken = (taken + [item.id]).suffix(Self.takenLimit)
            } else {
                takenHere = (takenHere + [item.id]).suffix(Self.takenLimit)
            }
            append(DraftInsert.suffix(for: item.pieces, after: slot.text), copies, to: slot, key)
            // Not for the sample computer: nothing of it is written, not even that it was used.
            if slot.kept { changed() }
        }
        FileStaging.discard(item.files)
        if show == .open { open(key) }
        return true
    }

    /// Compose opens with the pane's draft and the keyboard, now or when the pane is on screen.
    func open(_ key: TerminalHostPool.Key) {
        let slot = slots.slot(for: key)
        slot.takeUnsent()
        if pool?.host(for: key)?.showCompose() == true { return }
        // The pane is not on screen, or not the active one yet: Compose is open when it is, and
        // the keyboard comes if that is soon.
        slot.open = true
        owe(key)
    }

    /// Puts text and copies at the end of a draft.
    private func append(_ suffix: String, _ copies: [DraftFile], shared id: UUID? = nil, to slot: ComposeSlot, _ key: TerminalHostPool.Key) {
        // In the field on screen in place: the cursor's text, undo and an input method stay.
        if let host = pool?.host(for: key) { host.composeAppend(suffix) } else { slot.text += suffix }
        guard !copies.isEmpty || id != nil else { return }
        var draft = slot.draft.isEmpty ? slot.draft.next : slot.draft
        draft.files += copies
        if let id { draft.joined = (draft.joined ?? []) + [id] }
        draft.edited = Date()
        slot.draft = draft
    }

    enum Shared {
        case added
        /// Nothing was added.
        case refused(Refusal)
        /// The drafts couldn't be written, or it couldn't be taken out of the App Group.
        case notSaved
        /// `place` had no pane any more.
        case gone
    }

    /// Adds something shared from another app, once by its `id`, and never opens Compose over
    /// what the person does. On disk first, as a draft of its own; then `takeOut` takes it out of the
    /// App Group, and only then is it in the pane's draft: so nothing of it can be sent while it
    /// could be added again, whenever the app ends. `place` says which pane it goes to, or none;
    /// asked again after the write, in one turn with the rest. Where it isn't added, nothing of it
    /// is left on disk either. The files in `pieces` stay the caller's. `opened` returns once the
    /// person can see the app: until then it is on disk only.
    func addShared(_ id: UUID, _ pieces: [DraftPiece], takeOut: () -> Bool, opened: @MainActor () async -> Void = {}, to place: () -> TerminalHostPool.Key?) async -> Shared {
        guard await ready(), !received.contains(id), let key = place() else { return .gone }
        let slot = slots.slot(for: key), copies: [DraftFile]
        do { copies = try take(DraftItem(pieces: pieces).files, into: slot) } catch { return .refused(error) }
        let shared = ComposeDraft(id: id, text: DraftInsert.suffix(for: pieces, after: ""), files: copies, edited: Date())
        received.insert(id)
        slot.arrive(shared)
        changed()
        let written = await flush()
        await opened()
        let now = written ? place() : nil
        let there = now.map { slots.slot(for: $0) === slot } ?? false
        guard let now, there, takeOut() else {
            received.remove(id)
            slot.arrived(shared)
            changed()
            if written { await flush() }
            return written && !there ? .gone : .notSaved
        }
        received.remove(id)
        append(DraftInsert.suffix(for: [.text(shared.text)], after: slot.text), copies, shared: id, to: slot, now)
        slot.arrived(shared)
        // Compose is open when the person gets to the pane. One that is on screen now stays as it
        // is: they may be typing in it.
        let host = pool?.host(for: now)
        if host?.window == nil {
            slot.open = true
            host?.applyComposeSlot()
        }
        return .added
    }

    /// These are gone from the App Group.
    func forget(_ gone: Set<UUID>) {
        guard !received.isDisjoint(with: gone) else { return }
        received.subtract(gone)
        changed()
    }

    /// Why files can't join a draft.
    struct Refusal: Error {
        var text: String
        /// They fit once others are gone.
        var full = true
    }

    /// Copies files into the drafts' folder: all of them, or none. On one volume a copy takes no
    /// time and no room.
    private func take(_ files: [StagedFile], into slot: ComposeSlot) throws(Refusal) -> [DraftFile] {
        guard !files.isEmpty else { return [] }
        let total = (slots.files(kept: slot.kept).map(\.size) + files.map(\.size)).reduce(0, +)
        if slot.draft.files.count + files.count > ComposeDraft.fileLimit {
            throw Refusal(text: "A draft holds up to \(ComposeDraft.fileLimit) files. Remove some first.")
        }
        if total > ComposeDraft.bytesLimit {
            throw Refusal(text: "Drafts hold up to \(SendTarget.size(ComposeDraft.bytesLimit)). Send or remove some files first.")
        }
        var copies: [StagedFile] = []
        do {
            if slot.kept { try DraftStore.make(slot.folder.deletingLastPathComponent()) }
            for f in files { copies.append(try FileStaging.stage(copying: f.url, as: f.name, in: slot.folder)) }
        } catch {
            FileStaging.discard(copies)
            throw Refusal(text: "Couldn't read \(SendTarget.what(files.map(\.name))) on this \(DeviceWord.current).", full: false)
        }
        return copies.compactMap(DraftFile.init)
    }

    enum Handed {
        case added
        /// The drafts aren't read yet, or the draft didn't take it: nothing was added.
        case notReady
        /// The draft is for another agent.
        case otherAgent
    }

    /// Adds text meant for `agent` alone. The draft then goes to no other program
    /// (`TerminalHost.sendCompose`).
    func add(_ item: DraftItem, for agent: FrontProgram, to key: TerminalHostPool.Key) -> Handed {
        guard loaded else { return .notReady }
        let slot = slots.slot(for: key)
        guard slot.draft.recipient == nil || slot.draft.recipient == agent else { return .otherAgent }
        let wanted = slot.text + DraftInsert.suffix(for: item.pieces, after: slot.text)
        add(item, to: key, show: .quietly)
        guard slot.text == wanted else { return .notReady }
        slot.draft.recipient = agent
        return .added
    }

    // MARK: Replies from notifications

    /// The replies taken, newest last, and those of them that an earlier launch took.
    private var replies: [SavedReply] = []
    private var earlier: [SavedReply] = []
    /// How long a reply of an earlier launch holds back another to the same result: the longest one
    /// may take, and then as long as in one launch (`GlanceActions.Parts`).
    static let replyHold: TimeInterval = 40
    /// For what is said of a reply whose pane is gone: whether the app is in front, and what runs its
    /// argument now, or once the lock's cover is gone. Set by `AppModel`.
    var inFront: () -> Bool = { true }
    var whenOpen: @MainActor (@escaping @MainActor () -> Void) -> Void = { $0() }
    var tell: @MainActor (String, Notice.Action) -> Void = { Notice.shared.show($0, style: .neutral, action: $1) }
    /// Which drafts there are, or which of them the person has seen, changed. Set by `AppModel`.
    var draftsChanged: (() -> Void)?
    private var ids: Set<UUID> = []

    /// The drafts of a computer that Compose hasn't shown on screen. Nil until the drafts were read.
    func unopened(server: UUID) -> Set<UUID>? { loaded ? slots.unopened(server: server) : nil }

    enum Held {
        /// On disk, beside its pane's draft. `replyEnded` says what became of it.
        case held(ComposeSlot, ComposeDraft)
        /// It was taken before, by an earlier launch: how it ended, nil when that isn't known.
        case taken(SavedReply.End?)
        /// It couldn't be written.
        case notSaved
    }

    /// Takes a reply that is to be sent without the pane on screen, and returns once it is on disk
    /// as one that may have been typed, with its text as a draft: iOS may end the app at any moment
    /// after. The same `id` is held once, also after a relaunch. Without this nothing may be typed.
    func hold(_ text: String, id: UUID, answering wait: String, for key: TerminalHostPool.Key, now: Date) async -> Held {
        read()
        await loading?.value
        guard loaded else { return .notSaved }
        if let known = replies.first(where: { $0.id == id }) { return .taken(known.end) }
        let slot = slots.slot(for: key)
        // Nothing of the sample computer is ever written.
        guard slot.kept || store == nil else { return .notSaved }
        replies = (replies + [SavedReply(id: id, wait: wait, at: now)]).suffix(Self.takenLimit)
        let message = ComposeDraft(id: id, text: text, edited: now, maybeTyped: true)
        slot.startReply(message)
        changed()
        guard await flush() else {
            replyEnded(message, .kept, in: slot)
            return .notSaved
        }
        return .held(slot, message)
    }

    /// What became of a held reply. Written with the next `flush`. Its draft is for `agent` alone,
    /// where that is known, as whatever is meant for one agent.
    func replyEnded(_ message: ComposeDraft, _ end: SavedReply.End, for agent: FrontProgram? = nil, in slot: ComposeSlot) {
        if let i = replies.firstIndex(where: { $0.id == message.id }) { replies[i].end = end }
        slot.replyEnded(message, end, for: agent)
        changed()
        if end != .sent { prune() }
    }

    /// An earlier launch may have typed a reply to the same result a moment ago.
    func answeredEarlier(_ wait: String, now: Date) -> Bool {
        earlier.contains { $0.wait == wait && $0.end != .kept && abs(now.timeIntervalSince($0.at)) < Self.replyHold }
    }

    /// Tells of a change to the drafts there are, not of every letter.
    private func tellDrafts() {
        guard slots.ids != ids else { return }
        ids = slots.ids
        draftsChanged?()
    }

    // MARK: On disk

    /// Reads the drafts, once. Called whenever the app shows: a launch before the phone's first
    /// unlock can't read them, and tries again then. Once they are read it writes what a full
    /// disk refused before.
    func load() {
        shown = true
        if unsaid {
            unsaid = false
            say(Messages.sentUnknown)
        }
        guard store != nil, loading == nil else { return }
        guard !loaded else {
            // Tries again as from the start, without a second notice.
            failures = min(failures, 1)
            if failures > 0 { schedule(after: .zero) }
            prune()
            return
        }
        read()
    }

    private func read() {
        guard let store, loading == nil, !loaded else { return }
        loading = Task {
            defer { loading = nil }
            guard let read = await store.load() else { return }
            loaded = true
            received = Set(read.drafts.shared ?? [])
            taken = Array((read.drafts.taken + taken).suffix(Self.takenLimit))
            earlier = read.drafts.replies ?? []
            replies = earlier
            slots.restore(read.drafts.entries)
            ids = slots.ids
            draftsChanged?()
            let handed = early
            early = []
            // Nobody is left to take back files that don't fit.
            for h in handed where !add(h.item, to: h.key, show: h.show) { FileStaging.discard(h.item.files) }
            // The computers may have been read before the drafts were.
            prune()
            ended += read.left
            if unsaved || read.stale { changed() }
            // The app ended while they were on their way: nobody knows whether they ran.
            guard !read.left.isEmpty else { return }
            if shown { say(Messages.sentUnknown) } else { unsaid = true }
        }
    }

    /// Whether items can be added now, once a read that is under way has ended.
    func ready() async -> Bool {
        await loading?.value
        return loaded
    }

    /// The computers, their sessions or what is known of them changed.
    func prune() {
        guard !lost().isEmpty, shown else { return }
        whenOpen { [weak self] in self?.tellLost() }
    }

    /// Lets go what belongs to nothing any more. What it returns is kept: replies the person never saw
    /// in Compose, whose pane is gone.
    private func lost() -> [ComposeDraft] {
        guard let now = places() else { return [] }
        return slots.keep(servers: now.servers, replies: Set(replies.filter { $0.end != .sent }.map(\.id)), place: now.place)
    }

    /// Says once that they weren't sent, with their text to copy. Then they go.
    private func tellLost() {
        guard inFront() else { return }
        let gone = lost()
        guard !gone.isEmpty else { return }
        tell(Messages.replyPaneClosed(gone.count, unsure: gone.contains { $0.maybeTyped == true }), .copy(gone.map(\.text).joined(separator: "\n\n")))
        slots.remove(Set(gone.map(\.id)))
        _ = lost()
    }

    /// Writes what isn't on disk yet, now. The caller holds a background task meanwhile. False
    /// when that write failed.
    @discardableResult
    func flush() async -> Bool {
        await loading?.value
        guard let store else { return true }
        guard loaded else { return false }
        // Nothing new, but the last write may still be under way.
        guard unsaved else {
            await store.settle()
            return failures == 0
        }
        saving?.cancel()
        saving = nil
        unsaved = false
        number += 1
        tellDrafts()
        let ended = self.ended, gone = slots.unneeded
        let drafts = SavedDrafts(entries: slots.saved, taken: taken, shared: received.isEmpty ? nil : Array(received),
                                 replies: replies.isEmpty ? nil : replies)
        if await store.save(drafts, number: number, ended: ended, gone: gone) {
            self.ended.removeAll { ended.contains($0) }
            slots.removed(gone)
            let recovered = failures > 0
            failures = 0
            if recovered || !gone.isEmpty { freed?() }
            return true
        } else {
            unsaved = true
            failures += 1
            if failures == 1 { say(Messages.draftsNotSaved) }
            if saving == nil, failures <= retries.count { schedule(after: retries[failures - 1]) }
            return false
        }
    }

    private func changed() {
        guard store != nil else { return }
        unsaved = true
        // A write that is due takes this change along; a failed one's next try may be far off.
        guard loaded, saving == nil || failures > 0 else { return }
        schedule(after: Self.saveDelay)
    }

    private func schedule(after delay: Duration) {
        saving?.cancel()
        saving = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            saving = nil
            await flush()
        }
    }
}
