import Foundation

/// The messages sent to agents from this device, in memory and on disk (`MessageStore`). Owned by
/// `AppModel`. It never writes to a pane: a message goes back into a draft through `ComposeIntake`.
@MainActor
final class RecentMessages {
    private(set) var log = MessageLog() {
        didSet { if log.isEmpty != oldValue.isEmpty { observers.removeAll { !$0() } } }
    }
    private var observers: [@MainActor () -> Bool] = []
    /// The app's computers now. Set by `AppModel`.
    var servers: () -> Set<UUID>? = { nil }

    /// Nil lists nothing that is sent: a test launch, or the file is a newer app's.
    private var store: MessageStore?
    private var loading: Task<Void, Never>?
    private var loaded: Bool
    /// What was sent before the list was read.
    private var early: [(text: String, server: UUID, sent: Date)] = []
    private var writing: Task<Void, Never>?
    private var unsaved = false
    private var number = 0
    /// The last write failed, and a notice said so.
    private var failed = false
    private let say: @MainActor (String) -> Void

    /// `store` nil lists nothing that is sent (test launches).
    init(store: MessageStore? = nil, say: @escaping @MainActor (String) -> Void = { Notice.shared.show($0) }) {
        self.store = store
        self.say = say
        loaded = store == nil
        #if DEBUG
        if store == nil, UserDefaults.standard.bool(forKey: "recentMessages") { log = .demo }
        #endif
    }

    /// Calls `body` when the first message comes or the last one goes, until it returns false.
    func observe(_ body: @escaping @MainActor () -> Bool) { observers.append(body) }

    /// `text` arrived at an agent of `server`. The sample computer's is never listed.
    func sent(_ text: String, to server: UUID) {
        guard store != nil, !SampleComputer.isSample(server) else { return }
        guard loaded else { return early.append((text, server, Date())) }
        change { $0.add(text, server: server, now: Date()) }
    }

    @discardableResult
    func change<T>(_ body: (inout MessageLog) -> T) -> T {
        let before = log
        let result = body(&log)
        if log != before { save() }
        return result
    }

    /// Lets go what is too old or whose computer was removed.
    func tidy(now: Date = Date()) {
        guard loaded else { return }
        let servers = servers()
        change { $0.expire(now: now, servers: servers) }
    }

    /// Reads the list, once. Called whenever the app shows, as `ComposeIntake.load`: before the
    /// phone's first unlock it can't be read, and is tried again then.
    func load() {
        guard let store, loading == nil else { return }
        guard !loaded else {
            tidy()
            if unsaved { save() }
            return
        }
        loading = Task {
            defer { loading = nil }
            switch await store.load() {
            case .notNow: return
            case .notOurs:
                self.store = nil
                loaded = true
                early = []
                return
            case .list(let read): log = read
            }
            loaded = true
            let sent = early
            early = []
            change { log in for m in sent { log.add(m.text, server: m.server, now: m.sent) } }
            tidy()
        }
    }

    /// Returns once everything is on disk, or a second try failed too.
    func flush() async {
        await loading?.value
        await writing?.value
        guard unsaved else { return }
        save()
        await writing?.value
    }

    private func save() {
        guard let store else { return }
        unsaved = true
        number += 1
        let log = log, number = number
        writing = Task {
            if await store.save(log, number: number) {
                if number == self.number { unsaved = false }
                failed = false
            } else if !failed {
                failed = true
                say(Messages.messagesNotSaved)
            }
        }
    }
}

/// The list on disk, beside the drafts and protected as they are (`DraftStore`). Nothing of it is
/// ever logged.
actor MessageStore {
    private static let asidePrefix = "messages-aside-"
    private let folder: URL
    private var file: URL { folder.appendingPathComponent("messages.json") }
    private var loaded = false
    /// The number of the newest state written: an older one that arrives later is dropped.
    private var newest = 0

    init(folder: URL) { self.folder = folder }

    enum Read: Equatable {
        case list(MessageLog)
        /// It is there and can't be read now: nothing is written, and the next call tries again.
        case notNow
        /// A newer app's, or larger than any this app writes: it stays as it is, and nothing is written.
        case notOurs
    }

    func load(now: Date = Date()) -> Read {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(Self.asidePrefix) {
            let url = folder.appendingPathComponent(name)
            if let made = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               now.timeIntervalSince(made) > MessageLog.life { try? FileManager.default.removeItem(at: url) }
        }
        var log = MessageLog()
        do {
            guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max <= MessageLog.fileLimit else { return .notOurs }
            let data = try Data(contentsOf: file)
            struct Version: Decodable { var version: Int }
            if let version = try? JSONDecoder().decode(Version.self, from: data).version, version > MessageLog.current { return .notOurs }
            if let read = try? JSONDecoder().decode(MessageLog.self, from: data), read.version == MessageLog.current, read.isSound {
                log = read
            } else {
                // Damaged: kept beside, its days counted from now.
                try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
                try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("\(Self.asidePrefix)\(UUID().uuidString).json"))
            }
        } catch CocoaError.fileReadNoSuchFile {
            // Nothing was sent yet, or all of it was deleted.
        } catch {
            return .notNow
        }
        loaded = true
        return .list(log)
    }

    /// Writes the list as it is now; an empty one leaves no file. False when that failed.
    func save(_ log: MessageLog, number: Int) -> Bool {
        guard loaded else { return false }
        guard number > newest else { return true }
        do {
            if log.isEmpty {
                do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
            } else {
                try DraftStore.make(folder)
                try JSONEncoder().encode(log).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        } catch {
            return false
        }
        newest = number
        return true
    }
}

#if DEBUG
extension MessageLog {
    /// `-recentMessages YES`: made-up messages, in a test launch only.
    static var demo: MessageLog {
        var log = MessageLog()
        let texts = ["Run the tests, fix what fails, and tell me what you changed.",
                     "Review the diff on this branch. Look for races and missing error handling first, then for names that don't fit.",
                     "Commit this with a short message.",
                     "The filter chips jump when the list reloads.\n\nKeep their order stable and add a test for it.",
                     "Why does the build take so long now?"]
        for (i, text) in texts.reversed().enumerated() {
            log.add(text, server: SampleComputer.id, now: Date(timeIntervalSinceNow: Double(i - texts.count) * 600))
        }
        for message in log.recent.prefix(2).reversed() { _ = log.keep(message.id) }
        return log
    }
}
#endif
