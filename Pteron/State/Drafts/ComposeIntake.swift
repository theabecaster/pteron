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
    /// The panes' terminals. Set by `RootView`; without it a draft is added all the same.
    weak var pool: TerminalHostPool?
    /// The app's computers, and what is known of each now. Set by `AppModel`.
    var places: () -> (servers: Set<UUID>, place: (UUID) -> ComposeSlots.Place?)? = { nil }

    private let store: DraftStore?
    private var loading: Task<Void, Never>?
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
            // Where the mark couldn't be made the drafts are gone from disk: written again soon.
            if self?.store?.leaves(message.id, files: message.files.flatMap { [$0.id, $0.original].compactMap(\.self) }) == false { self?.changed() }
        }
        slots.ended = { [weak self] id in
            guard let self, self.store != nil else { return }
            self.ended.append(id)
            self.changed()
        }
    }

    /// The items added last, newest last.
    private(set) var taken: [UUID] = []
    /// The same for the drafts that aren't kept: nothing on disk says that they were there.
    private var takenHere: [UUID] = []
    static let takenLimit = 64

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
        let host = pool?.host(for: key)
        if !taken.contains(item.id), !takenHere.contains(item.id) {
            guard let copies = take(item.files, into: slot) else { return false }
            if slot.kept || store == nil {
                taken = (taken + [item.id]).suffix(Self.takenLimit)
            } else {
                takenHere = (takenHere + [item.id]).suffix(Self.takenLimit)
            }
            let suffix = DraftInsert.suffix(for: item.pieces, after: slot.text)
            // In the field on screen in place: the cursor's text, undo and an input method stay.
            if let host { host.composeAppend(suffix) } else { slot.text += suffix }
            if !copies.isEmpty {
                var draft = slot.draft
                draft.files += copies
                draft.edited = Date()
                slot.draft = draft
            }
            // Not for the sample computer: nothing of it is written, not even that it was used.
            if slot.kept { changed() }
        }
        FileStaging.discard(item.files)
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
            if slot.kept { try DraftStore.make(slot.folder.deletingLastPathComponent()) }
            for f in files { copies.append(try FileStaging.stage(copying: f.url, as: f.name, in: slot.folder)) }
        } catch {
            FileStaging.discard(copies)
            Notice.shared.show("Couldn't read \(SendTarget.what(files.map(\.name))) on this \(DeviceWord.current).")
            return nil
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

    // MARK: On disk

    /// Reads the drafts, once. Called whenever the app shows: a launch before the phone's first
    /// unlock can't read them, and tries again then. Once they are read it writes what a full
    /// disk refused before.
    func load() {
        guard let store, loading == nil else { return }
        guard !loaded else {
            // Tries again as from the start, without a second notice.
            failures = min(failures, 1)
            if failures > 0 { schedule(after: .zero) }
            return
        }
        loading = Task {
            defer { loading = nil }
            guard let read = await store.load() else { return }
            loaded = true
            taken = Array((read.drafts.taken + taken).suffix(Self.takenLimit))
            slots.restore(read.drafts.entries)
            let handed = early
            early = []
            // Nobody is left to take back files that don't fit.
            for h in handed where !add(h.item, to: h.key, show: h.show) { FileStaging.discard(h.item.files) }
            // The computers may have been read before the drafts were.
            prune()
            ended += read.left
            if unsaved || read.stale { changed() }
            // The app ended while they were on their way: nobody knows whether they ran.
            if !read.left.isEmpty { say(Messages.sentUnknown) }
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
        let ended = self.ended, gone = slots.unneeded
        if await store.save(SavedDrafts(entries: slots.saved, taken: taken), number: number, ended: ended, gone: gone) {
            self.ended.removeAll { ended.contains($0) }
            slots.removed(gone)
            failures = 0
        } else {
            unsaved = true
            failures += 1
            if failures == 1 { say(Messages.draftsNotSaved) }
            if saving == nil, failures <= retries.count { schedule(after: retries[failures - 1]) }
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
