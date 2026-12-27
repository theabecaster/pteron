import Foundation

/// The drafts as they are on disk.
struct SavedDrafts: Codable, Equatable, Sendable {
    static let current = 1

    struct Entry: Codable, Equatable, Sendable {
        var server: UUID
        var session: String
        var block: String
        var draft: ComposeDraft
        /// What waits behind the draft (`ComposeSlot.unsent`).
        var unsent: ComposeDraft

        var edited: Date { max(draft.edited, unsent.edited) }
    }

    var version = Self.current
    var entries: [Entry] = []
    /// The items added last (`ComposeIntake.taken`).
    var taken: [UUID] = []
}

/// Keeps the drafts in Application Support, so they outlive the app. An actor: reads and writes
/// run off the main thread, one at a time. Nothing of a draft is ever logged.
actor DraftStore {
    /// A draft nobody touched for this long goes (`Prefs`, Fixed choices).
    static let life: TimeInterval = 30 * 24 * 3600

    static var standardFolder: URL { URL.applicationSupportDirectory.appendingPathComponent("Drafts", isDirectory: true) }

    private let folder: URL
    private var file: URL { folder.appendingPathComponent("drafts.json") }
    private var loaded = false
    /// The number of the newest state written: an older one that arrives later is dropped.
    private var newest = 0

    init(folder: URL) {
        self.folder = folder
    }

    /// The drafts on disk, without those past their life. Nil when they are there and can't be
    /// read now (before the phone's first unlock): nothing is written then, and the next call
    /// tries again.
    func load(now: Date = Date()) -> SavedDrafts? {
        var saved = SavedDrafts()
        do {
            let data = try Data(contentsOf: file)
            struct Version: Decodable { var version: Int }
            let version = try? JSONDecoder().decode(Version.self, from: data).version
            if version == SavedDrafts.current, let read = try? JSONDecoder().decode(SavedDrafts.self, from: data) {
                saved = read
            } else {
                // A newer app's, or damaged: kept beside, never written over.
                try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("aside-\(UUID().uuidString).json"))
            }
        } catch CocoaError.fileReadNoSuchFile {
            // The first launch with drafts.
        } catch {
            return nil
        }
        saved.entries.removeAll { now.timeIntervalSince($0.edited) > Self.life }
        loaded = true
        return saved
    }

    /// Writes the drafts as they are now. False when that failed: the last ones stay on disk.
    @discardableResult
    func save(_ drafts: SavedDrafts, number: Int) -> Bool {
        guard loaded else { return false }
        guard number > newest else { return true }
        do {
            try makeFolder()
            try JSONEncoder().encode(drafts).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            return false
        }
        newest = number
        return true
    }

    /// Returns once the calls before it are done.
    func settle() {}

    private func makeFolder() throws {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}
