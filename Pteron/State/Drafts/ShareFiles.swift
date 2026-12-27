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
    func write(_ machines: [ShareTargets.Machine], recent: [String], number: Int, now: Date = Date()) {
        guard let box, number > newest else { return }
        newest = number
        let previous: ShareTargets?
        if let list { previous = list } else { previous = box.targets() }
        let next = ShareTargets(machines: machines, recent: recent, previous: previous, now: now)
        list = .some(next)
        try? box.write(next)
    }

    /// What waits, oldest first, once what is over its time has gone, and whether anything went
    /// unread since the last look.
    func look(now: Date = Date()) -> (items: [SharedItem], expired: Bool) {
        guard let box else { return ([], false) }
        box.sweep(now: now)
        return (box.items(), box.takeExpired())
    }

    /// Copies of an item's files for its draft to take: all of them, or nil. The item keeps its
    /// own until it is removed.
    func copies(of item: SharedItem) -> [StagedFile]? {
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
        return copies
    }

    func remove(_ id: UUID) { box?.remove(id) }
}
