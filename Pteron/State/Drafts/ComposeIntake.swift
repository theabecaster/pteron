import Foundation

/// The one way into a pane's draft for anything but the person's own typing: a quoted reply and
/// whatever else hands text to an agent. It only adds, at the end, and never sends. Owned by
/// `AppModel`, so sources without a pane on screen reach it too. It also keeps the drafts on
/// disk (`DraftStore`), read once, when the app first shows.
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
    private var loaded = false
    /// The write that is due, at most `saveDelay` after a change.
    private var saving: Task<Void, Never>?
    private var unsaved = false
    private var number = 0
    static let saveDelay: Duration = .milliseconds(500)

    /// `store` nil keeps the drafts for as long as the app runs (tests and test launches).
    init(store: DraftStore? = nil) {
        self.store = store
        slots.changed = { [weak self] in self?.changed() }
    }

    /// The items added last, newest last.
    private(set) var taken: [UUID] = []
    static let takenLimit = 64

    /// Adds `item` to the pane's draft. An item it has already added changes nothing.
    func add(_ item: DraftItem, to key: TerminalHostPool.Key, show: Show) {
        let slot = slots.slot(for: key)
        let host = pool?.host(for: key)
        if !taken.contains(item.id) {
            taken = (taken + [item.id]).suffix(Self.takenLimit)
            let suffix = DraftInsert.suffix(for: item.pieces, after: slot.text)
            // In the field on screen in place: the cursor's text, undo and an input method stay.
            if let host { host.composeAppend(suffix) } else { slot.text += suffix }
            changed()
        }
        guard show == .open else { return }
        if host?.showCompose() == true { return }
        // The pane is not on screen, or not the active one yet: Compose is open when it is, and
        // the keyboard comes if that is soon.
        slot.open = true
        pool?.owe(key, quiet: false)
    }

    // MARK: On disk

    /// Reads the drafts, once. Called whenever the app shows: a launch before the phone's first
    /// unlock can't read them, and tries again then.
    func load() {
        guard let store, !loaded, loading == nil else { return }
        loading = Task {
            defer { loading = nil }
            guard let saved = await store.load() else { return }
            loaded = true
            taken = Array((saved.taken + taken).suffix(Self.takenLimit))
            slots.restore(saved.entries)
            // The computers may have been read before the drafts were.
            prune()
            if unsaved { changed() }
        }
    }

    /// The computers, their sessions or what is known of them changed.
    func prune() {
        guard let now = places() else { return }
        slots.keep(servers: now.servers, place: now.place)
    }

    /// Writes what isn't on disk yet, now. The caller holds a background task meanwhile.
    func flush() async {
        await loading?.value
        guard let store, loaded else { return }
        // Nothing new, but the last write may still be under way.
        guard unsaved else { return await store.settle() }
        saving?.cancel()
        saving = nil
        unsaved = false
        number += 1
        if await !store.save(SavedDrafts(entries: slots.saved, taken: taken), number: number) { unsaved = true }
    }

    private func changed() {
        guard store != nil else { return }
        unsaved = true
        guard loaded, saving == nil else { return }
        saving = Task {
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled else { return }
            saving = nil
            await flush()
        }
    }
}
