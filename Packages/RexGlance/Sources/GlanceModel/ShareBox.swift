import Foundation

/// The hand-over from the share extension to the app: `share/` in a directory the caller passes,
/// the App Group's container or a temporary one in tests (docs/architecture.md, Share to Pteron).
///
/// - `targets.json`: written by the app only.
/// - `tmp/<time>-<id>/`: an item the extension is putting together.
/// - `inbox/<time>-<id>/`: a whole item. It gets here by one rename, so half of one is never
///   seen, and only the app takes it out, once it is in a draft on disk.
/// - `expired`: something was removed unread; the app says so and removes the file.
///
/// The time in a folder's name says how old it is, also when what is in it can't be read. Files
/// are copied on disk and never read into memory: the system ends an extension that uses much.
public struct ShareBox: Sendable {
    public static let fileLimit = 10
    /// The most one file weighs, and the most all items that wait do.
    public static let fileBytes: Int64 = 100_000_000
    public static let inboxBytes: Int64 = 200_000_000
    /// The longest text, in bytes.
    public static let textBytes = 64 * 1024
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

    /// The same for what an app hands over as bytes, with no file behind it.
    public func write(_ data: Data, as name: String, index: Int, into item: URL, before: Int64) throws -> SharedItem.File {
        try add(as: name, size: Int64(data.count), index: index, into: item, before: before) { try data.write(to: $0) }
    }

    private func add(as name: String, size: Int64, index: Int, into item: URL, before: Int64, put: (URL) throws -> Void) throws -> SharedItem.File {
        guard index < Self.fileLimit else { throw ShareProblem.tooMany }
        guard size <= Self.fileBytes, before + size <= Self.inboxBytes else { throw ShareProblem.tooBig }
        let file = SharedItem.File(name: Self.clean(name), size: size), url = Self.place(of: file, index, in: item)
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
        guard items().map(\.bytes).reduce(item.bytes, +) <= Self.inboxBytes else { throw ShareProblem.full }
        do {
            try JSONEncoder().encode(item).write(to: folder.appendingPathComponent("item.json"), options: Self.options)
            try make(inbox)
            try FileManager.default.moveItem(at: folder, to: inbox.appendingPathComponent(folder.lastPathComponent, isDirectory: true))
        } catch {
            throw ShareProblem.noRoom
        }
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

    /// Where an item's files are, in its order.
    public func files(of item: SharedItem) -> [URL] {
        guard let name = names(in: inbox).first(where: { $0.hasSuffix(item.id.uuidString) }) else { return [] }
        return item.files.enumerated().map { Self.place(of: $1, $0, in: inbox.appendingPathComponent(name, isDirectory: true)) }
    }

    /// Removes an item. It leaves the inbox in one step, so half of it is never offered again.
    public func remove(_ id: UUID) {
        guard let name = names(in: inbox).first(where: { $0.hasSuffix(id.uuidString) }) else { return }
        let from = inbox.appendingPathComponent(name), aside = tmp.appendingPathComponent(name)
        try? make(tmp)
        let moved: Void? = try? FileManager.default.moveItem(at: from, to: aside)
        try? FileManager.default.removeItem(at: moved == nil ? from : aside)
    }

    /// Removes what is over its time. Run by the app and by the extension, so nothing stays
    /// for good where only one of them is used.
    public func sweep(now: Date = Date()) {
        for name in names(in: tmp) where Self.age(name, now) > Self.tmpLife {
            try? FileManager.default.removeItem(at: tmp.appendingPathComponent(name))
        }
        for name in names(in: inbox) where Self.age(name, now) > Self.life {
            try? FileManager.default.removeItem(at: inbox.appendingPathComponent(name))
            try? Data().write(to: expired)
        }
    }

    /// Whether an item was removed unread since the last call.
    public func takeExpired() -> Bool { (try? FileManager.default.removeItem(at: expired)) != nil }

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
        item.appendingPathComponent("\(index)", isDirectory: true).appendingPathComponent(clean(file.name))
    }

    /// One path component that a disk takes, with its extension kept.
    static func clean(_ name: String) -> String {
        let last = (name.split(separator: "/").last.map(String.init) ?? "").replacingOccurrences(of: "\0", with: "")
        guard !last.isEmpty, last != ".", last != ".." else { return "File" }
        guard last.utf8.count > 200 else { return last }
        let ext = (last as NSString).pathExtension, end = ext.isEmpty || ext.utf8.count > 16 ? "" : "." + ext
        var base = String(last.dropLast(end.count))
        while base.utf8.count + end.utf8.count > 200 { base.removeLast() }
        return base + end
    }

    /// Protected until the phone's first unlock, as the drafts are, and left out of backups.
    private func make(_ url: URL) throws {
        if !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: Self.protection)
            var root = folder, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: Self.protection)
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
