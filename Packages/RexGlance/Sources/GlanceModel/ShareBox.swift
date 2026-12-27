import Foundation

/// The hand-over from the share extension to the app: `share/` in a directory the caller passes,
/// the App Group's container or a temporary one in tests (docs/architecture.md, Share to Pteron).
///
/// - `targets.json`: written by the app only.
/// - `tmp/<time>-<id>/`: an item the extension is putting together.
/// - `inbox/<time>-<id>/`: a whole item. It gets here by one rename and leaves by one, so half of
///   one is never seen. Only the app takes it out, once it is in a draft on disk.
/// - `expired`: something is removed unread; the app says so and then removes the file.
/// - `lock`: held by the extension from the check that an item fits until it is in the inbox, as
///   two apps' share sheets can add at once. Never by the app: iOS ends an app that is suspended
///   with a lock in the group.
///
/// The time in a folder's name says how old it is, also when what is in it can't be read. Files
/// are copied on disk and never read into memory: the system ends an extension that uses much.
public struct ShareBox: Sendable {
    public static let fileLimit = 10
    /// The most one file weighs, and the most all items that wait do.
    public static let fileBytes: Int64 = 100_000_000
    public static let inboxBytes: Int64 = 200_000_000
    /// The most items that wait, so that text alone has a limit too.
    public static let itemLimit = 100
    /// The longest text with its links, and the longest message, in bytes.
    public static let textBytes = 64 * 1024
    public static let messageBytes = 16 * 1024
    /// The most that is taken of what an app hands over in memory, with no file behind it.
    public static let looseBytes = 32_000_000
    /// An item the app never got to add goes after this long.
    public static let life: TimeInterval = 7 * 24 * 3600
    /// What the extension left half done, when the system ended it, goes after this long.
    public static let tmpLife: TimeInterval = 3600
    /// The Darwin notification that says an item came, for the app beside the share sheet.
    public static let addedNote = "\(GlanceStore.appGroup).shared"

    private let folder: URL

    public init(directory: URL) {
        folder = directory.appendingPathComponent("share", isDirectory: true)
    }

    /// The one in the App Group's container. Nil when the target has no such group.
    public static func shared() -> ShareBox? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GlanceStore.appGroup).map(ShareBox.init(directory:))
    }

    private var targetsFile: URL { folder.appendingPathComponent("targets.json") }
    private var inbox: URL { folder.appendingPathComponent("inbox", isDirectory: true) }
    private var tmp: URL { folder.appendingPathComponent("tmp", isDirectory: true) }
    private var expired: URL { folder.appendingPathComponent("expired") }
    private var lock: URL { folder.appendingPathComponent("lock") }

    // MARK: The agents

    /// Nil when there is no list, or one from a newer app.
    public func targets() -> ShareTargets? {
        guard let data = try? Data(contentsOf: targetsFile), let read = try? JSONDecoder().decode(ShareTargets.self, from: data),
              read.v == ShareTargets.current else { return nil }
        return read
    }

    public func write(_ targets: ShareTargets) throws {
        try make(folder)
        try JSONEncoder().encode(targets).write(to: targetsFile, options: Self.options)
    }

    // MARK: Putting an item in (the extension)

    /// An empty folder for the item `id`.
    public func begin(_ id: UUID, now: Date = Date()) throws -> URL {
        let url = tmp.appendingPathComponent("\(Int(now.timeIntervalSince1970))-\(id.uuidString)", isDirectory: true)
        do { try make(url) } catch { throw ShareProblem.noRoom }
        return url
    }

    /// Copies a file into an item's folder, as its file number `index`. `before`: what the files
    /// before it weigh.
    public func copy(_ source: URL, as name: String, index: Int, into item: URL, before: Int64) throws -> SharedItem.File {
        // A link would be copied as one.
        let source = source.resolvingSymlinksInPath()
        guard let facts = try? FileManager.default.attributesOfItem(atPath: source.path), facts[.type] as? FileAttributeType == .typeRegular,
              let size = (facts[.size] as? NSNumber)?.int64Value else { throw ShareProblem.unreadable }
        return try add(as: name, size: size, index: index, into: item, before: before) {
            try FileManager.default.copyItem(at: source, to: $0)
        }
    }

    /// The same for what an app hands over as bytes, with no file behind it: a picture at most.
    public func write(_ data: Data, as name: String, index: Int, into item: URL, before: Int64) throws -> SharedItem.File {
        guard data.count <= Self.looseBytes else { throw ShareProblem.tooBig }
        return try add(as: name, size: Int64(data.count), index: index, into: item, before: before) { try data.write(to: $0) }
    }

    private func add(as name: String, size: Int64, index: Int, into item: URL, before: Int64, put: (URL) throws -> Void) throws -> SharedItem.File {
        guard index < Self.fileLimit else { throw ShareProblem.tooMany }
        guard size <= Self.fileBytes, before + size <= Self.inboxBytes else { throw ShareProblem.tooBig }
        let file = SharedItem.File(name: UploadName.sanitize(name), size: size), url = Self.place(of: file, index, in: item)
        do {
            // Not with the folders above it: a cancelled item's folder is gone and stays so.
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: false,
                                                    attributes: Self.protection)
            try put(url)
            // A copy keeps its source's protection, which may be none or one the app can't read under.
            if let protection = Self.protection { try FileManager.default.setAttributes(protection, ofItemAtPath: url.path) }
        } catch {
            throw ShareProblem.noRoom
        }
        return file
    }

    /// The item is whole: from here on it is the app's.
    public func commit(_ item: SharedItem, in folder: URL) throws {
        guard item.message.utf8.count <= Self.messageBytes,
              (item.text?.utf8.count ?? 0) + (item.link?.utf8.count ?? 0) <= Self.textBytes else { throw ShareProblem.tooLong }
        do {
            try JSONEncoder().encode(item).write(to: folder.appendingPathComponent("item.json"), options: Self.options)
            try make(inbox)
        } catch {
            throw ShareProblem.noRoom
        }
        try locked {
            // By what is on disk, also for an item that can't be read; none is read for this.
            let names = names(in: inbox), size = Self.weight(folder)
            guard size <= Self.inboxBytes else { throw ShareProblem.tooBig }
            guard names.count < Self.itemLimit,
                  names.reduce(size, { $0 + Self.weight(inbox.appendingPathComponent($1)) }) <= Self.inboxBytes else { throw ShareProblem.full }
            do {
                try FileManager.default.moveItem(at: folder, to: inbox.appendingPathComponent(folder.lastPathComponent, isDirectory: true))
            } catch {
                throw ShareProblem.noRoom
            }
        }
    }

    /// Runs `body` while no other process does. The system lets go of the lock of one that ends.
    private func locked(_ body: () throws -> Void) throws {
        let file = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw ShareProblem.noRoom }
        defer { close(file) }
        let end = Date(timeIntervalSinceNow: 5)
        while flock(file, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < end else { throw ShareProblem.busy }
            usleep(20_000)
        }
        try body()
    }

    /// What a folder's files weigh.
    private static func weight(_ folder: URL) -> Int64 {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        var sum: Int64 = 0
        while let file = files?.nextObject() as? URL { sum += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return sum
    }

    // MARK: Taking it out (the app)

    /// The items that wait, oldest first. One that can't be read (a newer extension's) is left
    /// where it is, until its time is over.
    public func items() -> [SharedItem] {
        names(in: inbox).compactMap { name in
            guard let data = try? Data(contentsOf: inbox.appendingPathComponent(name).appendingPathComponent("item.json")),
                  let item = try? JSONDecoder().decode(SharedItem.self, from: data), item.v == SharedItem.current,
                  name.hasSuffix(item.id.uuidString) else { return nil }
            return item
        }
    }

    /// The ids of all that is in the inbox, also of what can't be read.
    /// Nil when it can't be looked into.
    public func ids() -> Set<UUID>? {
        do {
            return Set(try FileManager.default.contentsOfDirectory(atPath: inbox.path).compactMap { UUID(uuidString: String($0.suffix(36))) })
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            return nil
        }
    }

    /// Where an item's files are, in its order.
    public func files(of item: SharedItem) -> [URL] {
        guard let name = names(in: inbox).first(where: { $0.hasSuffix(item.id.uuidString) }) else { return [] }
        return item.files.enumerated().map { Self.place(of: $1, $0, in: inbox.appendingPathComponent(name, isDirectory: true)) }
    }

    /// The person picked another agent for an item: written over the first one. False when it
    /// couldn't be, or the item is gone.
    public func retarget(_ id: UUID, to row: ShareTargets.Row) -> Bool {
        guard var item = items().first(where: { $0.id == id }),
              let name = names(in: inbox).first(where: { $0.hasSuffix(id.uuidString) }) else { return false }
        item.target = row
        let file = inbox.appendingPathComponent(name).appendingPathComponent("item.json")
        return (try? JSONEncoder().encode(item).write(to: file, options: Self.options)) != nil
    }

    /// Removes an item. False when it is still there.
    @discardableResult
    public func remove(_ id: UUID) -> Bool {
        guard let name = names(in: inbox).first(where: { $0.hasSuffix(id.uuidString) }) else { return true }
        return takeOut(name)
    }

    /// In one step, so half of an item is never offered again; its files go after that.
    private func takeOut(_ name: String) -> Bool {
        let aside = tmp.appendingPathComponent(name)
        guard (try? make(tmp)) != nil,
              (try? FileManager.default.moveItem(at: inbox.appendingPathComponent(name), to: aside)) != nil else { return false }
        try? FileManager.default.removeItem(at: aside)
        return true
    }

    /// Removes what is over its time. Run by the app and by the extension, so nothing stays
    /// for good where only one of them is used.
    public func sweep(now: Date = Date()) {
        for name in names(in: tmp) where Self.age(name, now) > Self.tmpLife {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
        }
        for name in names(in: inbox) where Self.age(name, now) > Self.life {
            // Noted first: nothing goes without a word, whenever this ends.
            guard (try? Data().write(to: expired)) != nil else { return }
            _ = takeOut(name)
        }
    }

    /// Whether an item was removed unread and the person wasn't told yet.
    public var hasExpired: Bool { FileManager.default.fileExists(atPath: expired.path) }

    /// They were.
    public func expiryTold() { try? FileManager.default.removeItem(at: expired) }

    // MARK: Names and folders

    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    /// A folder whose name says no time is as old as can be.
    private static func age(_ name: String, _ now: Date) -> TimeInterval {
        now.timeIntervalSince1970 - (name.split(separator: "-").first.flatMap { TimeInterval($0) } ?? 0)
    }

    /// Each file has a folder of its own, so two of one name don't collide.
    private static func place(of file: SharedItem.File, _ index: Int, in item: URL) -> URL {
        item.appendingPathComponent("\(index)", isDirectory: true).appendingPathComponent(UploadName.sanitize(file.name))
    }

    /// Protected until the phone's first unlock, as the drafts are, and left out of backups.
    private func make(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: Self.protection)
        // Asked each time: an earlier run may have ended before it was done.
        var root = folder
        root.removeAllCachedResourceValues()
        guard try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
    }

    private static var protection: [FileAttributeKey: Any]? {
        #if os(macOS)
        nil
        #else
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #endif
    }

    private static var options: Data.WritingOptions {
        #if os(macOS)
        [.atomic]
        #else
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #endif
    }
}
