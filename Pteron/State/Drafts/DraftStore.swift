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
/// A message that leaves gets a mark of its own, a small file named by its draft's id
/// (`leaves`), because the drafts on disk may be half a second old and still hold it as unsent.
/// The mark wins over them: a draft with one may have been sent, and is never offered again. It
/// names the message's files too: one that went by itself is still in its draft on disk, and is
/// taken out of there with the text left as it is. So it names what was shared into the message,
/// which may still be a draft of its own there.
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

    init(folder: URL) {
        self.folder = folder
    }

    /// What `load` found.
    struct Read: Sendable {
        /// The drafts to offer: none past its life, none that may have been sent.
        var drafts: SavedDrafts
        /// The messages that were on their way when the app ended.
        var left: [UUID]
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
        let left = names.compactMap { $0.hasPrefix(Self.markPrefix) ? UUID(uuidString: String($0.dropFirst(Self.markPrefix.count))) : nil }
        let onDisk = saved.entries
        for i in saved.entries.indices {
            for j in saved.entries[i].drafts.indices {
                saved.entries[i].drafts[j].files.removeAll { sent.contains($0.id) || $0.original.map(sent.contains) == true }
            }
            saved.entries[i].drafts.removeAll { left.contains($0.id) || sent.contains($0.id) || $0.isEmpty || now.timeIntervalSince($0.edited) > Self.life }
            if let review = saved.entries[i].review, now.timeIntervalSince(review.edited) > Self.life { saved.entries[i].review = nil }
        }
        saved.entries.removeAll { $0.drafts.isEmpty && $0.review == nil }
        loaded = true
        named = Self.copies(in: onDisk)
        sweep(keeping: saved)
        return Read(drafts: saved, left: left, stale: saved.entries != onDisk || !left.isEmpty)
    }

    /// A file set aside holds drafts too, last changed when the file was.
    private func expireAside(_ name: String, now: Date) {
        let url = folder.appendingPathComponent(name)
        guard let edited = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              now.timeIntervalSince(edited) > Self.life else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Removes the copies no draft names: their message may have been sent, their draft's life is
    /// over, or a run that was killed left them. Not while a list that was set aside may name them.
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

    /// Writes the drafts as they are now, then lets go of the marks of the messages in `ended`
    /// and of the copies in `gone`, which these drafts no longer hold. False when the write
    /// failed: the last ones stay on disk, and so do the copies they name, but no others.
    @discardableResult
    func save(_ drafts: SavedDrafts, number: Int, ended: [UUID] = [], gone: Set<UUID> = []) -> Bool {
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
        for id in ended { try? FileManager.default.removeItem(at: mark(id)) }
        return true
    }

    /// Marks a message as sent, in the turn its first byte leaves and before it does. The one
    /// thing done on the caller's thread: it makes one small file, and a wait here would let the
    /// screen change between the check for it and the write. Where even that fails (a full
    /// disk) the message goes all the same and this returns false: the drafts have to be written
    /// again without it. Should the app end before that, it is offered once more. The file stays,
    /// as it holds the other drafts, and replies that must not be typed twice.
    nonisolated func leaves(_ id: UUID, files: [UUID] = []) -> Bool {
        let path = mark(id).path, names = Data(files.map(\.uuidString).joined(separator: "\n").utf8)
        if FileManager.default.createFile(atPath: path, contents: names) { return true }
        // The first message ever sent: no folder yet.
        try? Self.make(folder)
        return FileManager.default.createFile(atPath: path, contents: names)
    }

    private static func copies(in entries: [SavedDrafts.Entry]) -> Set<UUID> { Set(entries.flatMap(\.drafts).flatMap(\.files).map(\.id)) }

    /// Returns once the calls before it are done.
    func settle() {}

    private nonisolated func mark(_ id: UUID) -> URL { folder.appendingPathComponent(Self.markPrefix + id.uuidString) }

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
