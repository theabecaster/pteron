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

    let slots = ComposeSlots()
    /// The panes' terminals. Set by `RootView`; without it a draft is added all the same.
    weak var pool: TerminalHostPool?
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
        slots.changed = { [weak self] in self?.changed() }
        slots.leaves = { [weak self] id in
            // Where the mark couldn't be made the drafts are gone from disk: written again soon.
            if self?.store?.leaves(id) == false { self?.changed() }
        }
        slots.ended = { [weak self] id in
            guard let self, self.store != nil else { return }
            self.ended.append(id)
            self.changed()
        }
    }

    /// The items added last, newest last.
    private(set) var taken: [UUID] = []
    static let takenLimit = 64

    /// Adds `item` to the pane's draft. An item it has already added changes nothing.
    func add(_ item: DraftItem, to key: TerminalHostPool.Key, show: Show) {
        guard loaded else { return early.append((item, key, show)) }
        let slot = slots.slot(for: key)
        let host = pool?.host(for: key)
        if !taken.contains(item.id) {
            taken = (taken + [item.id]).suffix(Self.takenLimit)
            let suffix = DraftInsert.suffix(for: item.pieces, after: slot.text)
            // In the field on screen in place: the cursor's text, undo and an input method stay.
            if let host { host.composeAppend(suffix) } else { slot.text += suffix }
            changed()
        }
        if show == .open { open(key) }
    }

    /// Compose opens with the pane's draft and the keyboard, now or when the pane is on screen.
    func open(_ key: TerminalHostPool.Key) {
        let slot = slots.slot(for: key)
        slot.takeUnsent()
        if pool?.host(for: key)?.showCompose() == true { return }
        // The pane is not on screen, or not the active one yet: Compose is open when it is, and
        // the keyboard comes if that is soon.
        slot.open = true
        pool?.owe(key, quiet: false)
    }

    /// The panes of a computer with something still to be sent. Nil until the drafts were read.
    func panesWithDrafts(server: UUID) -> Set<String>? {
        loaded ? slots.panesWithDrafts(server: server) : nil
    }

    enum Held {
        /// On disk, as a message of the slot that is on its way (`ComposeSlot.startSend`).
        case held(ComposeSlot, ComposeDraft)
        /// It was held before. `isDraft`: it is still to be sent, so nothing of it ever left.
        case taken(isDraft: Bool)
        /// It couldn't be written.
        case notSaved
    }

    /// Takes a message that is to be sent without the pane on screen, and returns once it is on
    /// disk: iOS may end the app at any moment after. The same `id` is held once, also after a
    /// relaunch.
    func hold(_ text: String, id: UUID, for key: TerminalHostPool.Key) async -> Held {
        read()
        await loading?.value
        guard loaded else { return .notSaved }
        let slot = slots.slot(for: key)
        guard !taken.contains(id) else { return .taken(isDraft: slot.holds(id)) }
        taken = (taken + [id]).suffix(Self.takenLimit)
        let message = ComposeDraft(id: id, text: text, edited: Date())
        slot.startSend(message)
        changed()
        guard await flush() else {
            slot.sendEnded(message, .unsent)
            return .notSaved
        }
        return .held(slot, message)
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
            taken = Array((read.drafts.taken + taken).suffix(Self.takenLimit))
            slots.restore(read.drafts.entries)
            let handed = early
            early = []
            for h in handed { add(h.item, to: h.key, show: h.show) }
            // The computers may have been read before the drafts were.
            prune()
            ended += read.left
            if unsaved || read.stale { changed() }
            // The app ended while they were on their way: nobody knows whether they ran.
            guard !read.left.isEmpty else { return }
            if shown { say(Messages.sentUnknown) } else { unsaid = true }
        }
    }

    /// The computers, their sessions or what is known of them changed.
    func prune() {
        guard let now = places() else { return }
        slots.keep(servers: now.servers, place: now.place)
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
        let ended = self.ended
        if await store.save(SavedDrafts(entries: slots.saved, taken: taken), number: number, ended: ended) {
            self.ended.removeAll { ended.contains($0) }
            failures = 0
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
