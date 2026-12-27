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
    }

    var version = Self.current
    var entries: [Entry] = []
    /// The items added last (`ComposeIntake.taken`).
    var taken: [UUID] = []
}

/// Keeps the drafts in Application Support, so they outlive the app. An actor: the drafts are
/// read and written off the main thread, one at a time. Nothing of a draft is ever logged.
///
/// A message that leaves gets a mark of its own, an empty file named by its draft's id
/// (`leaves`), because the drafts on disk may be half a second old and still hold it as unsent.
/// The mark wins over them: a draft with one may have been sent, and is never offered again.
actor DraftStore {
    /// A draft nobody touched for this long goes (`Prefs`, Fixed choices).
    static let life: TimeInterval = 30 * 24 * 3600

    static var standardFolder: URL { URL.applicationSupportDirectory.appendingPathComponent("Drafts", isDirectory: true) }

    private static let markPrefix = "sent-", asidePrefix = "aside-"
    private let folder: URL
    private nonisolated var file: URL { folder.appendingPathComponent("drafts.json") }
    private var loaded = false
    /// The number of the newest state written: an older one that arrives later is dropped.
    private var newest = 0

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
        var saved = SavedDrafts(), names: [String] = []
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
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
            saved.entries[i].drafts.removeAll { left.contains($0.id) || now.timeIntervalSince($0.edited) > Self.life }
        }
        saved.entries.removeAll { $0.drafts.isEmpty }
        loaded = true
        return Read(drafts: saved, left: left, stale: saved.entries != onDisk || !left.isEmpty)
    }

    /// A file set aside holds drafts too, last changed when the file was.
    private func expireAside(_ name: String, now: Date) {
        let url = folder.appendingPathComponent(name)
        guard let edited = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              now.timeIntervalSince(edited) > Self.life else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Writes the drafts as they are now, then lets go of the marks of the messages in `ended`,
    /// which these drafts no longer hold. False when the write failed: the last ones stay on disk.
    @discardableResult
    func save(_ drafts: SavedDrafts, number: Int, ended: [UUID] = []) -> Bool {
        guard loaded else { return false }
        guard number > newest else { return true }
        do {
            try makeFolder()
            try JSONEncoder().encode(drafts).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            return false
        }
        newest = number
        for id in ended { try? FileManager.default.removeItem(at: mark(id)) }
        return true
    }

    /// Marks a message as sent, in the turn its first byte leaves and before it does. The one
    /// thing done on the caller's thread: it makes one empty file, and a wait here would let the
    /// screen change between the check for it and the write. Where even that fails (a full
    /// disk), the drafts file goes instead, so nothing sent is offered again, and this returns
    /// false: the drafts that are left have to be written again.
    nonisolated func leaves(_ id: UUID) -> Bool {
        let path = mark(id).path
        if FileManager.default.createFile(atPath: path, contents: nil) { return true }
        // The first message ever sent: no folder yet.
        try? makeFolder()
        if FileManager.default.createFile(atPath: path, contents: nil) { return true }
        try? FileManager.default.removeItem(at: file)
        return false
    }

    /// Returns once the calls before it are done.
    func settle() {}

    private nonisolated func mark(_ id: UUID) -> URL { folder.appendingPathComponent(Self.markPrefix + id.uuidString) }

    private nonisolated func makeFolder() throws {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}
