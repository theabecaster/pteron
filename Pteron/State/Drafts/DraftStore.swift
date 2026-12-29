import Foundation

/// The drafts as they are on disk.
struct SavedDrafts: Codable, Equatable, Sendable {
    static let current = 1

    struct Entry: Codable, Equatable, Sendable {
        var server: UUID
        var session: String
        var block: String
        /// The pane's draft, then what waits behind it (`ComposeSlot.unsent`). Never empty ones.
        var drafts: [ComposeDraft]
        /// The pane's comments on changes (docs/changes.md).
        var review: ChangesReview.Saved?
    }

    var version = Self.current
    var entries: [Entry] = []
    /// The items added last (`ComposeIntake.taken`).
    var taken: [UUID] = []
    /// The items shared from other apps that are in a draft, or were, and still in the App Group
    /// (`ComposeIntake.received`). Nil for none.
    var shared: [UUID]?
    /// The replies taken from notifications, newest last. Nil: written before there were any.
    var replies: [SavedReply]?
}

/// A reply taken from a finished agent's notification (`ReplySender`). It is on disk before
/// anything goes to the computer, so a later launch knows that it may have been typed.
struct SavedReply: Codable, Equatable, Sendable {
    enum End: String, Codable, Sendable {
        case sent
        /// Nothing was typed.
        case kept
        /// Some of it was typed, or may have been.
        case unsure
    }

    /// Names the tap and its text (`ReplySender.id`), and the text's draft.
    var id: UUID
    /// The result it answers (`GlanceActions.waitKey`).
    var wait: String
    var at: Date
    /// Nil while it is under way, and for good when the app ended meanwhile.
    var end: End?
}

/// Keeps the drafts in Application Support, so they outlive the app. An actor: the drafts are
/// read and written off the main thread, one at a time. Nothing of a draft is ever logged.
///
/// A message is on disk before it is sent, as one that may be in its pane already, and stays there
/// until it is known to have arrived (`ComposeSlot.saved`). An earlier version made a small file for each
/// instead, named by the draft's id, with the ids of its files and of what was shared into it (`marks`).
actor DraftStore {
    /// A draft nobody touched for this long goes (`Prefs`, Fixed choices).
    static let life: TimeInterval = 30 * 24 * 3600

    /// The files of drafts, each in a folder named by its id.
    nonisolated var files: URL { folder.appendingPathComponent("files", isDirectory: true) }
    /// Folders older than this are an earlier run's.
    private let started = Date()

    static var standardFolder: URL { URL.applicationSupportDirectory.appendingPathComponent("Drafts", isDirectory: true) }

    private static let markPrefix = "sent-", asidePrefix = "aside-"
    private nonisolated let folder: URL
    private nonisolated var file: URL { folder.appendingPathComponent("drafts.json") }
    private var loaded = false
    /// The number of the newest state written: an older one that arrives later is dropped.
    private var newest = 0
    /// The copies the drafts on disk name.
    private var named: Set<UUID> = []
    /// The marks an earlier version left. They go once the drafts were written with what they say.
    private var marks: [String] = []

    init(folder: URL) {
        self.folder = folder
    }

    /// What `load` found.
    struct Read: Sendable {
        /// The drafts to offer: none past its life.
        var drafts: SavedDrafts
        /// The disk holds more than `drafts` or marks: it has to be written again.
        var stale: Bool
    }

    /// The drafts on disk. Nil when they are there and can't be read now (before the phone's
    /// first unlock): nothing is written then, and the next call tries again.
    func load(now: Date = Date()) -> Read? {
        var saved = SavedDrafts(), names: [String] = [], sent: Set<UUID> = []
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            for name in names where name.hasPrefix(Self.markPrefix) {
                if let id = UUID(uuidString: String(name.dropFirst(Self.markPrefix.count))) { sent.insert(id) }
                let mark = try Data(contentsOf: folder.appendingPathComponent(name))
                sent.formUnion(String(decoding: mark, as: UTF8.self).split(separator: "\n").compactMap { UUID(uuidString: String($0)) })
            }
            let data = try Data(contentsOf: file)
            struct Version: Decodable { var version: Int }
            let version = try? JSONDecoder().decode(Version.self, from: data).version
            if version == SavedDrafts.current, let read = try? JSONDecoder().decode(SavedDrafts.self, from: data) {
                saved = read
            } else {
                // A newer app's, or damaged: kept beside, never written over.
                try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("\(Self.asidePrefix)\(UUID().uuidString).json"))
            }
        } catch CocoaError.fileReadNoSuchFile {
            // The first launch with drafts.
        } catch {
            return nil
        }
        for name in names where name.hasPrefix(Self.asidePrefix) { expireAside(name, now: now) }
        marks = names.filter { $0.hasPrefix(Self.markPrefix) }
        let onDisk = saved.entries
        for i in saved.entries.indices {
            for j in saved.entries[i].drafts.indices where saved.entries[i].drafts[j].isNamed(in: sent) {
                saved.entries[i].drafts[j].maybeTyped = true
            }
            saved.entries[i].drafts.removeAll { $0.isEmpty || now.timeIntervalSince($0.edited) > Self.life }
            if let review = saved.entries[i].review, now.timeIntervalSince(review.edited) > Self.life { saved.entries[i].review = nil }
        }
        saved.entries.removeAll { $0.drafts.isEmpty && $0.review == nil }
        loaded = true
        named = Self.copies(in: onDisk)
        sweep(keeping: saved)
        return Read(drafts: saved, stale: saved.entries != onDisk || !marks.isEmpty)
    }

    /// A file set aside holds drafts too, last changed when the file was.
    private func expireAside(_ name: String, now: Date) {
        let url = folder.appendingPathComponent(name)
        guard let edited = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              now.timeIntervalSince(edited) > Self.life else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Removes the copies no draft names: their draft's life is over, or a run that was killed left
    /// them. Not while a list that was set aside may name them.
    private func sweep(keeping saved: SavedDrafts) {
        let disk = FileManager.default
        guard let names = try? disk.contentsOfDirectory(atPath: folder.path),
              !names.contains(where: { $0.hasPrefix(Self.asidePrefix) }) else { return }
        let named = Set(Self.copies(in: saved.entries).map(\.uuidString))
        for dir in (try? disk.contentsOfDirectory(at: files, includingPropertiesForKeys: [.creationDateKey])) ?? []
        where !named.contains(dir.lastPathComponent) {
            guard let made = try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate, made < started else { continue }
            try? disk.removeItem(at: dir)
        }
    }

    /// Writes the drafts as they are now, then lets go of the copies in `gone`, which these drafts no
    /// longer hold. False when the write
    /// failed: the last ones stay on disk, and so do the copies they name, but no others.
    @discardableResult
    func save(_ drafts: SavedDrafts, number: Int, gone: Set<UUID> = []) -> Bool {
        guard loaded else { return false }
        // Written or not, a newer state doesn't need them either.
        defer {
            for id in newest >= number ? gone : gone.subtracting(named) {
                try? FileManager.default.removeItem(at: files.appendingPathComponent(id.uuidString))
            }
        }
        guard number > newest else { return true }
        do {
            try Self.make(folder)
            try JSONEncoder().encode(drafts).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            return false
        }
        newest = number
        named = Self.copies(in: drafts.entries)
        for name in marks { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        marks = []
        return true
    }

    private static func copies(in entries: [SavedDrafts.Entry]) -> Set<UUID> { Set(entries.flatMap(\.drafts).flatMap(\.files).map(\.id)) }

    /// The number of the newest state on disk, once the calls before it are done.
    func settle() -> Int { newest }

    /// The drafts' folder, protected and left out of backups with all that is in it. Asked before
    /// each write of text or files: one that is there may have been made without the second.
    static func make(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var url = folder
        url.removeAllCachedResourceValues()
        guard try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}

private extension ComposeDraft {
    /// Whether it, one of its files, or what was shared into it is one of `sent`.
    func isNamed(in sent: Set<UUID>) -> Bool {
        !sent.isDisjoint(with: [id] + files.flatMap { [$0.id, $0.original].compactMap(\.self) } + (joined ?? []))
    }
}
