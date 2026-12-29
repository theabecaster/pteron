import CoreGraphics
import Foundation
import RexKit

/// A tab as it was last seen, to read while its computer doesn't answer: the text of the panes that
/// showed, where they stood, and since when that text is not the newest (docs/architecture.md, Last tab).
struct SavedTab: Codable, Equatable, Sendable {
    struct Pane: Codable, Equatable, Sendable {
        var block: String
        /// Its place in the splits' area, normalized; nil for a pane alone in the tab.
        var rect: CGRect?
        /// VT text (`GhosttyCore.savedText`), written for a grid of `cols` by `rows`.
        var text: String
        var cols: Int
        var rows: Int
    }

    /// What a grid was made for: with another font the same area holds another one.
    struct Look: Codable, Equatable, Sendable {
        var font: String
        var size: Double
    }

    var selection: Selection
    /// The computer's address then. At another one it is another computer.
    var address: String
    /// The pane that was active: the tab is live again when this one is.
    var active: String
    var title: String
    /// The panes' area with the keyboard down, and how far of it runs past the safe area. Zero where the
    /// panes' places can't be used again (a floating window on screen): then only the active one shows.
    var canvas: CGSize
    var reach: CGFloat
    var look: Look
    /// When the active pane was last current.
    var date: Date
    var panes: [Pane]
}

/// The panes' area as it is on screen with the keyboard down: only what `WindowScreen` measured, which is
/// all it writes as it draws. Where the panes stand in it is worked out when a tab's text is taken.
struct PaneArea: Equatable {
    var canvas: CGSize
    /// How far `canvas` runs past the safe area.
    var reach: CGFloat
    /// Where it starts, in the root's coordinates, as `crease` is.
    var minX: CGFloat?
    var crease: CGRect?

    /// The panes of `w` with their normalized places, as `WindowScreen` draws them, on a bent fold too: a
    /// pane alone has none. Nil under floating windows, whose places a saved tab doesn't take over.
    func places(of w: WindowInfo, active: String, zoomed: Bool, fontSize: Double) -> [(block: String, rect: CGRect?)]? {
        guard w.visibleFloating.isEmpty, canvas != .zero else { return nil }
        let legible = PaneBottom.inside(canvas, restReach: reach)
        guard !zoomed, w.splitsFit(legible, fontSize: fontSize), let layout = w.layout else { return [(active, nil)] }
        let pad = PaneLayout.splitPadding, leaves = layout.leaves
        let book = minX.flatMap {
            BookSplit.decide(leaves: leaves.map(\.rect), splits: layout.splits, areaWidth: canvas.width - pad * 2, areaMinX: $0 + pad,
                             crease: crease, canvas: legible, fontSize: fontSize)
        }
        return leaves.map { ($0.id, book?.rect($0.rect) ?? $0.rect) }
    }
}

/// A tab's text still in the terminals that hold it. They are named on the main thread; `read` is for
/// another, one pane after the other.
struct SavedTabSource: Sendable {
    /// Its panes have no text yet.
    var tab: SavedTab
    /// One for each pane.
    var cores: [GhosttyCore]

    /// Nil when the active pane has no text to give. Without another pane's the places don't hold, and
    /// only the active one is kept.
    func read() -> SavedTab? {
        var out = tab
        out.panes = []
        for (pane, core) in zip(tab.panes, cores) {
            guard let saved = core.savedText() else { continue }
            var full = pane
            (full.text, full.cols, full.rows) = (saved.text, saved.cols, saved.rows)
            out.panes.append(full)
        }
        guard out.panes.contains(where: { $0.block == out.active }) else { return nil }
        if out.panes.count < tab.panes.count {
            out.panes.removeAll { $0.block != out.active }
            out.canvas = .zero
        }
        return out
    }
}

/// "Last seen 5 min ago".
enum LastSeen {
    static func text(_ date: Date, now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "Last seen just now" }
        if minutes < 60 { return "Last seen \(minutes) min ago" }
        let hours = minutes / 60
        if hours < 24 { return "Last seen \(hours) \(hours == 1 ? "hour" : "hours") ago" }
        return "Last seen \(hours / 24) \(hours / 24 == 1 ? "day" : "days") ago"
    }
}

// MARK: - On disk

/// The names of a computer's sessions and tabs, in order, as they were when it last synced.
struct SavedTitles: Codable, Equatable, Sendable {
    struct Session: Codable, Equatable, Sendable {
        var id: String
        var title: String
        var tabs: [String]
    }

    var server: UUID
    var address: String
    var date: Date
    var sessions: [Session]
}

/// Keeps the tab last on screen and the names of the sessions in one file, for the next launch to show
/// until the computer answers. An actor: it reads the terminals and the file off the main thread, one
/// thing at a time. Nothing of it is ever logged.
///
/// Each call carries the computers the app has then, and only the newest call's count: a save under way
/// can't bring back one that was removed, or that has another address.
actor LastTabStore {
    /// A part of the file goes when its own date is this old (`Prefs`, Fixed choices).
    static let life: TimeInterval = 7 * 24 * 3600
    static func isOld(_ date: Date, now: Date = Date()) -> Bool { now.timeIntervalSince(date) > life }

    struct Record: Codable, Equatable, Sendable {
        static let current = 1

        var version = Self.current
        var tab: SavedTab?
        var titles: [SavedTitles] = []
    }

    /// The computers of the app and their addresses, as the `serial`th call knows them.
    struct Computers: Sendable {
        var serial: Int
        var addresses: [UUID: String]
    }

    enum Tab: Sendable {
        /// Nothing newer to save: what the file has stays.
        case keep
        case saved(SavedTab)
        case live(SavedTabSource)
    }

    static var standardFolder: URL { URL.applicationSupportDirectory.appendingPathComponent("LastTab", isDirectory: true) }

    private let folder: URL
    private var file: URL { folder.appendingPathComponent("tab.json") }
    /// What the file holds; nil until it was read. The file can't be read while the phone is locked, but
    /// it can be written: a save needs this to keep the parts it has nothing newer for.
    private var record: Record?
    private var computers: Computers?
    /// The file doesn't hold `record`: the last write failed.
    private var stale = false

    init(folder: URL) { self.folder = folder }

    /// Nil when the file is there and can't be read now (a locked phone): nothing is deleted or written
    /// then, and the next call tries again.
    func load(_ computers: Computers, now: Date = Date()) -> Record? {
        take(computers)
        guard let was = record ?? read() else { return nil }
        put(was, over: was, now: now)
        return record
    }

    /// The app goes to the background. `titles`: of the computers that have synced; the others keep the
    /// ones they had, with their date.
    func save(_ tab: Tab, titles: [SavedTitles], _ computers: Computers, now: Date = Date()) {
        guard take(computers), let was = record ?? read() else { return }
        var new = was
        switch tab {
        case .keep: break
        case .saved(let tab): new.tab = tab
        case .live(let source): if let tab = source.read() { new.tab = tab }
        }
        let fresh = Set(titles.map(\.server))
        new.titles = new.titles.filter { !fresh.contains($0.server) } + titles
        put(new, over: was, now: now)
    }

    /// A computer was removed, or its address changed: nothing of it stays.
    func keep(_ computers: Computers, now: Date = Date()) {
        guard take(computers) else { return }
        guard let was = record ?? read() else {
            // What it holds can't be known, so all of it goes.
            try? FileManager.default.removeItem(at: file)
            return
        }
        put(was, over: was, now: now)
    }

    /// False for a call that a newer one overtook.
    @discardableResult
    private func take(_ new: Computers) -> Bool {
        if let computers, new.serial < computers.serial { return false }
        computers = new
        return true
    }

    private func put(_ new: Record, over was: Record, now: Date) {
        var kept = new
        if let tab = kept.tab, !stays(tab.selection.serverID, tab.address, tab.date, now) { kept.tab = nil }
        kept.titles.removeAll { !stays($0.server, $0.address, $0.date, now) }
        record = kept
        guard kept != was || stale else { return }
        do {
            try write(kept)
            stale = false
        } catch {
            stale = true
            // An older file is better than none, unless it holds what must not stay.
            if kept != new { try? FileManager.default.removeItem(at: file) }
        }
    }

    private func stays(_ server: UUID, _ address: String, _ date: Date, _ now: Date) -> Bool {
        computers?.addresses[server] == address && !Self.isOld(date, now: now)
    }

    private func read() -> Record? {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return Record()
        } catch {
            return nil
        }
        struct Version: Decodable { var version: Int }
        let decoder = JSONDecoder()
        if (try? decoder.decode(Version.self, from: data))?.version == Record.current, let record = try? decoder.decode(Record.self, from: data) {
            return record
        }
        // Another version's, or damaged.
        try? FileManager.default.removeItem(at: file)
        return Record()
    }

    private func write(_ record: Record) throws {
        guard record.tab != nil || !record.titles.isEmpty else {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            return
        }
        try DraftStore.make(folder)
        // A save can come just after the phone was locked.
        try JSONEncoder().encode(record).write(to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}

/// What the app does with that file: read at a launch, once its scene shows; written as it goes to the
/// background; rewritten when a computer goes, and at a return without what has become too old.
@MainActor
@Observable
final class LastTabFile {
    /// Nil in a test launch, which neither reads nor changes it.
    @ObservationIgnored private let store: LastTabStore?
    /// The newest call's.
    @ObservationIgnored private var computers = LastTabStore.Computers(serial: 0, addresses: [:])
    @ObservationIgnored private var reading = false
    @ObservationIgnored private var wasRead = false
    /// The names in the file, by computer.
    private var titles: [UUID: SavedTitles] = [:]

    init(store: LastTabStore?) { self.store = store }

    /// Reads the file off the main thread and offers its tab to the launch's window, once. Nothing waits
    /// for it. At a later return only what has become too old goes, from the file and from here.
    func load(for window: WindowModel, _ servers: [ServerConnection], now: Date = Date()) {
        guard let store, !reading else { return }
        reading = true
        let computers = known(servers)
        Task {
            let record = await store.load(computers, now: now)
            reading = false
            guard let record else { return }
            hold(record.titles)
            guard !wasRead else { return }
            wasRead = true
            if let tab = record.tab { window.savedTabs.offer(tab) }
        }
    }

    /// Not of a computer that went while the file was read.
    private func hold(_ new: [SavedTitles]) {
        let kept = Dictionary(new.filter { computers.addresses[$0.server] == $0.address }.map { ($0.server, $0) }, uniquingKeysWith: { a, _ in a })
        if kept != titles { titles = kept }
    }

    /// The sessions a computer had, while it hasn't said which it has.
    func sessions(of server: ServerConnection) -> [SavedTitles.Session] {
        guard !server.synced, server.sessions.isEmpty, let saved = titles[server.id], saved.address == server.config.url else { return [] }
        return saved.sessions
    }

    /// Saves the tab of the window in front and the names of the sessions. Here only what is needed is
    /// collected; the store reads the terminals and writes.
    func save(_ window: WindowModel, _ servers: [ServerConnection]) {
        guard let store else { return }
        let task = BackgroundTask(name: "last_tab") {}
        let tab = window.savedTabs.leaving(), computers = known(servers), now = Date()
        let fresh = servers.filter { $0.synced && !$0.isSample }.map { SavedTitles($0, date: now) }
        Task {
            await store.save(tab, titles: fresh, computers)
            task.end()
        }
    }

    func keep(_ servers: [ServerConnection]) {
        guard let store else { return }
        let computers = known(servers)
        hold(Array(titles.values))
        Task { await store.keep(computers) }
    }

    private func known(_ servers: [ServerConnection]) -> LastTabStore.Computers {
        let addresses = Dictionary(uniqueKeysWithValues: servers.filter { !$0.isSample }.map { ($0.id, $0.config.url) })
        computers = .init(serial: computers.serial + 1, addresses: addresses)
        return computers
    }
}

extension SavedTitles {
    @MainActor init(_ server: ServerConnection, date: Date) {
        self.init(server: server.id, address: server.config.url, date: date, sessions: server.orderedSessions.map { e in
            Session(id: e.id, title: e.label, tabs: server.views[e.id]?.windows.map { WindowTitle.of($0, server: server) } ?? [])
        })
    }
}
