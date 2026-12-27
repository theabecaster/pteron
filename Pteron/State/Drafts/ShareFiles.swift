import Foundation
import GlanceModel

/// The app's side of the App Group's `share/` (`ShareBox`), off the main thread and one thing at
/// a time. Without an App Group there is nothing: no list is written and no item is found.
actor ShareFiles {
    /// Finds the box: asked once, here, and never on the launch path.
    private let find: @Sendable () -> ShareBox?
    private var found: ShareBox??
    /// The list on disk, read once and then the last one written.
    private var list: ShareTargets??
    private var newest = 0
    /// Nothing new shows: the list is written again after this long all the same, for its age.
    static let refresh: TimeInterval = 60

    init(box: @escaping @Sendable () -> ShareBox?) {
        find = box
    }

    private var box: ShareBox? {
        if let found { return found }
        let box = find()
        found = .some(box)
        return box
    }

    /// Writes the agents as they are now. `number`: a list that comes after a newer one is dropped.
    /// `redacted`: without a name. `always` false: only if it shows something else than the last one, or that one is old.
    /// False when `redacted` and the names from before are still on disk.
    @discardableResult
    func write(_ machines: [ShareTargets.Machine], recent: [String], number: Int, always: Bool = true, redacted: Bool = false, now: Date = Date()) -> Bool {
        guard let box, number > newest else { return true }
        newest = number
        let previous: ShareTargets?
        if let list { previous = list } else { previous = box.targets() }
        let named = ShareTargets(machines: machines, recent: recent, previous: previous, now: now)
        // The finished one, with what it carries over from the file before.
        let next = redacted ? named.redacted() : named
        if !always, let previous, next.shows(previous), abs(now.timeIntervalSince(previous.asOf)) < Self.refresh { return true }
        guard (try? box.write(next)) != nil else {
            // A full disk. Without a list the sheet says to open the app.
            guard redacted else { return true }
            guard box.removeTargets() else { return false }
            list = .some(nil)
            return true
        }
        list = .some(next)
        return true
    }

    /// What waits, oldest first, once what is over its time has gone. `ids`: of all that is there,
    /// also of what can't be read; nil when that isn't known. `expired`: something went unread, and `expiryTold` wasn't called.
    func look(now: Date = Date()) -> (items: [SharedItem], ids: Set<UUID>?, expired: Bool) {
        guard let box else { return ([], nil, false) }
        box.sweep(now: now)
        return (box.items(), box.ids(), box.hasExpired)
    }

    func expiryTold() { box?.expiryTold() }

    /// False when that couldn't be written: the item keeps the agent it had.
    func retarget(_ id: UUID, to row: ShareTargets.Row) -> Bool { box?.retarget(id, to: row) ?? false }

    /// Copies of an item's files for its draft to take: all of them, or nil. The item keeps its
    /// own until it is removed. `takeOut` takes it out of the App Group on the caller's thread, by
    /// one rename, so nothing can come between that and what the caller does next; false when it
    /// is still there.
    func copies(of item: SharedItem) -> (files: [StagedFile], takeOut: @Sendable () -> Bool)? {
        guard let box else { return nil }
        let urls = box.files(of: item)
        guard urls.count == item.files.count else { return nil }
        var copies: [StagedFile] = []
        for (url, file) in zip(urls, item.files) {
            guard let copy = try? FileStaging.stage(copying: url, as: file.name) else {
                FileStaging.discard(copies)
                return nil
            }
            copies.append(copy)
        }
        return (copies, { [id = item.id] in
            guard let deleteFiles = box.takeOut(id) else { return false }
            Task.detached(priority: .utility) { deleteFiles() }
            return true
        })
    }

    /// False when it is still there.
    func remove(_ id: UUID) -> Bool { box?.remove(id) ?? true }
}
