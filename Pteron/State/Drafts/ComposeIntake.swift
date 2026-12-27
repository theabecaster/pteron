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

    let slots: ComposeSlots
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
    /// The files the drafts named at the last write.
    private var onDisk: Set<UUID> = []
    static let saveDelay: Duration = .milliseconds(500)

    /// `store` nil keeps the drafts for as long as the app runs (tests and test launches).
    init(store: DraftStore? = nil) {
        self.store = store
        slots = ComposeSlots(folder: store?.files ?? FileStaging.outgoing)
        slots.changed = { [weak self] in self?.changed() }
    }

    /// The items added last, newest last.
    private(set) var taken: [UUID] = []
    static let takenLimit = 64

    /// Adds `item` to the pane's draft. An item it has already added changes nothing. False when
    /// its files don't fit or can't be read: then nothing was added, and they are still the
    /// caller's. A notice says why.
    @discardableResult
    func add(_ item: DraftItem, to key: TerminalHostPool.Key, show: Show) -> Bool {
        let slot = slots.slot(for: key)
        let host = pool?.host(for: key)
        if !taken.contains(item.id) {
            let files = item.pieces.compactMap { if case .file(let f) = $0 { f } else { nil } }
            guard let copies = take(files, into: slot) else { return false }
            taken = (taken + [item.id]).suffix(Self.takenLimit)
            let suffix = DraftInsert.suffix(for: item.pieces, after: slot.text)
            // In the field on screen in place: the cursor's text, undo and an input method stay.
            if let host { host.composeAppend(suffix) } else { slot.text += suffix }
            if !copies.isEmpty {
                var draft = slot.draft
                draft.files += copies
                draft.edited = Date()
                slot.draft = draft
                FileStaging.discard(files)
            }
            changed()
        }
        guard show == .open else { return true }
        if host?.showCompose() == true { return true }
        // The pane is not on screen, or not the active one yet: Compose is open when it is, and
        // the keyboard comes if that is soon.
        slot.open = true
        pool?.owe(key, quiet: false)
        return true
    }

    /// Copies files into the drafts' folder: all of them, or none (nil). On one volume a copy
    /// takes no time and no room.
    private func take(_ files: [StagedFile], into slot: ComposeSlot) -> [DraftFile]? {
        guard !files.isEmpty else { return [] }
        let total = (slots.files.map(\.size) + files.map(\.size)).reduce(0, +)
        if slot.draft.files.count + files.count > ComposeDraft.fileLimit {
            Notice.shared.show("A draft holds up to \(ComposeDraft.fileLimit) files. Remove some first.", style: .neutral)
            return nil
        }
        if total > ComposeDraft.bytesLimit {
            Notice.shared.show("Drafts hold up to \(SendTarget.size(ComposeDraft.bytesLimit)). Send or remove some files first.",
                               style: .neutral)
            return nil
        }
        var copies: [StagedFile] = []
        do {
            if store != nil { try DraftStore.make(slots.folder.deletingLastPathComponent()) }
            for f in files { copies.append(try FileStaging.stage(copying: f.url, as: f.name, in: slots.folder)) }
        } catch {
            FileStaging.discard(copies)
            Notice.shared.show("Couldn't read \(SendTarget.what(files.map(\.name))) on this \(DeviceWord.current).")
            return nil
        }
        return copies.compactMap(DraftFile.init)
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
            onDisk = Set(saved.entries.flatMap { $0.draft.files + $0.unsent.files }.map(\.id))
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
        // A file goes only once the drafts on disk don't name it.
        let now = Set(slots.files.map(\.id)), gone = onDisk.subtracting(now)
        onDisk = now
        if await !store.save(SavedDrafts(entries: slots.saved, taken: taken), number: number, gone: gone) {
            unsaved = true
            onDisk.formUnion(gone)
        }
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
