import Foundation
import GlanceModel
import RexKit

/// Puts what was shared from other apps into the drafts of the agents it was shared to
/// (docs/architecture.md, Share to Pteron). It never sends, and shows no pane by itself.
///
/// An item waits in the App Group until a draft holds it on disk, and is taken out before the person
/// can send it. The drafts' file names it (`ComposeIntake.received`) from the one to the other: that
/// record decides, so whenever the app ends nothing is lost and nothing is there twice.
@MainActor
final class ShareIntake {
    /// Where an item's agent is now.
    enum Place: Equatable {
        /// Its computer isn't connected, or not read yet: nothing is decided.
        case unknown
        case here(TerminalHostPool.Key)
        case gone(Gone)
        /// Its computer was removed from the app.
        case removed
    }

    enum Gone {
        case paneClosed
        /// Another program is in the pane, or none.
        case agentEnded
        /// An agent like it is there, and whether it is the same one can't be told.
        case unsure
        /// None was picked yet: the share sheet named nobody (`ShareTargets.picksInApp`).
        case unpicked
    }

    /// `picked`: the person picked the agent in the app, from what ran at that moment.
    var place: (_ row: ShareTargets.Row, _ picked: Bool) -> Place = { _, _ in .unknown }

    /// Puts a pane on screen. False when it can't be.
    var show: (TerminalHostPool.Key) -> Bool = { _ in false }
    /// Asks the person which agent gets an item instead: `pick` or `delete` is the answer.
    var ask: (SharedItem) -> Void = { _ in }
    /// The computers and their agents, and the tabs shown last: what the share sheet lists.
    var machines: () -> [ShareTargets.Machine] = { [] }
    var recent: () -> [String] = { [] }
    /// The list names nobody.
    var redacts: () -> Bool = { false }
    /// It should name nobody, and the names from before couldn't be removed from the disk.
    private(set) var namesLeft = false
    /// Runs something now, or once the lock's cover is gone: nothing is added and nothing is said
    /// under it. One that waits does for all.
    var whenOpen: @MainActor (@escaping @MainActor () -> Void) -> Void = { $0() }

    private let files: ShareFiles?
    private let compose: ComposeIntake
    private let say: @MainActor (String, Notice.Action?) -> Void

    /// `files` nil: nothing is shared with this launch (tests, test launches).
    init(files: ShareFiles?, compose: ComposeIntake,
         say: @escaping @MainActor (String, Notice.Action?) -> Void = { Notice.shared.show($0, style: .neutral, action: $1) }) {
        self.files = files
        self.compose = compose
        self.say = say
        compose.freed = { [weak self] in
            guard let self, !self.stuck.isEmpty else { return }
            self.stuck = []
            self.check()
        }
    }

    /// This launch takes what is shared.
    var isOn: Bool { files != nil }

    // MARK: What waits

    private(set) var waiting: [SharedItem] = []
    /// Items the person was told of that couldn't be added. Told again at the next return.
    private var told: Set<UUID> = []
    /// Those of them that wait for room: tried again once files of drafts went or drafts can be
    /// written again, or at a return.
    private var stuck: Set<UUID> = []
    /// Items the person picked another agent for since this launch.
    private var picked: Set<UUID> = []
    /// Items the person deleted since this launch: a look that was under way may still find them.
    private var deleted: Set<UUID> = []
    private var lookDue = false
    private var again = false
    private(set) var work: Task<Void, Never>?

    /// The app came to the front, or something was shared beside it. `returned`: from the background.
    func look(returned: Bool = false) {
        if returned {
            told = []
            stuck = []
        }
        lookDue = true
        check()
    }

    /// A computer's agents or panes were read, or one of them changed.
    func check() {
        guard files != nil, lookDue || !waiting.isEmpty else { return }
        // One at a time waits for the cover to go, and what is under way may (`opened`).
        guard work == nil else {
            again = true
            return
        }
        whenOpen { [weak self] in self?.start() }
    }

    /// Returns once no cover is over the app: it may have come while something was read or written.
    private func opened() async {
        await withCheckedContinuation { go in whenOpen { go.resume() } }
    }

    private func start() {
        guard work == nil else {
            again = true
            return
        }
        work = Task {
            repeat {
                again = false
                await run()
            } while again
            work = nil
        }
    }

    /// The person picked another agent for an item. From here on it goes to no other: one that is
    /// being added to its first agent is taken back from there (`add`). Returns once that is on
    /// disk; false when it couldn't be written, and a notice said so.
    func pick(_ row: ShareTargets.Row, for id: UUID) async -> Bool {
        // It may have been added before this: its own agent is back.
        guard let files, let waits = waiting.first(where: { $0.id == id }) else { return true }
        let first = waits.target
        aim(id, at: row)
        let isFirst = picked.insert(id).inserted
        told.remove(id)
        stuck.remove(id)
        await work?.value
        let back = await compose.flush()
        // Added by now, to this agent. Or picked for a third one meanwhile: that one is written.
        guard let target = waiting.first(where: { $0.id == id })?.target else { return true }
        let kept = back ? await files.retarget(id, to: target) : false
        guard let now = waiting.first(where: { $0.id == id })?.target else { return true }
        guard kept else {
            if now == row {
                aim(id, at: first)
                if isFirst { picked.remove(id) }
                told.insert(id)
            }
            say(Messages.sharedPickNotSaved, nil)
            return false
        }
        check()
        return true
    }

    private func aim(_ id: UUID, at row: ShareTargets.Row?) {
        if let i = waiting.firstIndex(where: { $0.id == id }) { waiting[i].target = row }
    }

    private func placeNow(_ item: SharedItem) -> Place {
        // Until a computer's agents are known there is nobody to pick.
        guard let target = item.target else { return machines().contains { $0.rows != nil } ? .gone(.unpicked) : .unknown }
        return place(target, picked.contains(item.id))
    }

    /// The person doesn't want it any more: as `pick`, and it goes nowhere.
    func delete(_ id: UUID) async -> Bool {
        guard let files else { return true }
        deleted.insert(id)
        waiting.removeAll { $0.id == id }
        await work?.value
        // First, as it may be what fills the disk.
        if await files.remove(id) {
            await compose.flush()
            return true
        }
        deleted.remove(id)
        say(Messages.sharedNotDeleted, nil)
        look()
        return false
    }

    private func run() async {
        // Before the phone's first unlock neither the drafts nor the items can be read.
        guard let files, await compose.ready() else { return }
        var news: [String] = [], expired = false
        if lookDue {
            lookDue = false
            let found = await files.look()
            if let ids = found.ids { compose.forget(compose.received.subtracting(ids)) }
            // What the person picked since that was read wins.
            let now = Dictionary(waiting.map { ($0.id, $0.target) }, uniquingKeysWith: { $1 })
            waiting = found.items.filter { !deleted.contains($0.id) }.map { item in
                var item = item
                item.target = now[item.id] ?? item.target
                return item
            }
            expired = found.expired
            if expired { news.append(Messages.sharedExpired) }
        }
        // In a draft since before this launch, which ended before they were taken out.
        await letGo(files)
        var added: [SharedItem] = [], gone: SharedItem?, full: SharedItem?
        for id in waiting.map(\.id) where !compose.received.contains(id) {
            // As it is now: the person may have picked or deleted while another one was added.
            guard let item = waiting.first(where: { $0.id == id }) else { continue }
            switch placeNow(item) {
            case .unknown:
                continue
            case .removed:
                guard await files.remove(item.id) else { continue }
                waiting.removeAll { $0.id == item.id }
                news.append(Messages.sharedToRemoved(item))
            case .gone(let why):
                guard gone == nil, told.insert(item.id).inserted else { continue }
                gone = item
                news.append(Messages.sharedGone(item, why))
            case .here:
                guard !stuck.contains(item.id) else { continue }
                switch await add(item, from: files) {
                case .added:
                    waiting.removeAll { $0.id == item.id }
                    added.append(item)
                case .gone:
                    // The pane closed, its agent ended, or the person wants it elsewhere: looked at again.
                    again = true
                case .refused(let refusal):
                    stuck.insert(item.id)
                    guard told.insert(item.id).inserted else { continue }
                    if refusal.full { full = item }
                    news.append(refusal.full ? Messages.sharedWaits(item, refusal.text) : Messages.sharedUnreadable(item))
                case .notSaved:
                    stuck.insert(item.id)
                    if told.insert(item.id).inserted {
                        news.append(Messages.sharedUnreadable(item))
                    } else {
                        // Not again and again on a disk that is full now and then: at the next look.
                        waiting.removeAll { $0.id == item.id }
                    }
                }
            }
        }
        if !added.isEmpty { news.append(Messages.shared(added)) }
        guard !news.isEmpty else { return }
        await opened()
        // One notice for all of it: another would take the place of the first.
        say(news.joined(separator: " "), gone.map(choose) ?? showing(full.map { [$0] } ?? added))
        if expired { await files.expiryTold() }
    }

    private func add(_ item: SharedItem, from files: ShareFiles) async -> ComposeIntake.Shared {
        guard let copies = await files.copies(of: item) else { return .notSaved }
        defer { FileStaging.discard(copies.files) }
        // Asked again after each wait: the pane may have closed, or the person deleted the item
        // or picked another agent for it.
        return await compose.addShared(item.id, item.texts.map(DraftPiece.text) + copies.files.map(DraftPiece.file),
                                       takeOut: copies.takeOut, opened: opened) { [weak self] in
            guard let self, self.waiting.contains(where: { $0.id == item.id && $0.target == item.target }),
                  case .here(let key) = self.placeNow(item) else { return nil }
            return key
        }
    }

    /// Removes the items that are in a draft on disk. One that can't be is tried again at the next look.
    private func letGo(_ files: ShareFiles) async {
        for item in waiting where compose.received.contains(item.id) {
            waiting.removeAll { $0.id == item.id }
            if await files.remove(item.id) { compose.forget([item.id]) }
        }
    }

    private func choose(_ item: SharedItem) -> Notice.Action {
        Notice.Action(title: "Choose Agent") { [weak self] in self?.ask(item) }
    }

    /// Show Pane, where everything went to one agent.
    private func showing(_ items: [SharedItem]) -> Notice.Action? {
        guard let item = items.last, items.allSatisfy({ $0.target?.id == item.target?.id }) else { return nil }
        return Notice.Action(title: "Show Pane") { [weak self] in
            guard let self else { return }
            guard case .here(let key) = self.placeNow(item), self.show(key) else {
                return self.say(Messages.paneClosed, nil)
            }
            self.compose.open(key)
        }
    }

    // MARK: The agents to pick from

    static let writeDelay: Duration = .seconds(2)
    private var writing: Task<Void, Never>?
    private var number = 0

    /// Something the list shows may have changed: it is written soon if it did, for a share beside
    /// the app.
    func agentsChanged() {
        guard files != nil, writing == nil else { return }
        writing = Task {
            try? await Task.sleep(for: Self.writeDelay)
            guard !Task.isCancelled else { return }
            writing = nil
            await write(always: false).value
        }
    }

    /// Writes the list as it is at this call. As the app leaves the front this comes before its
    /// connections are told, after which nothing is known any more.
    @discardableResult
    func write(always: Bool = true) -> Task<Void, Never> {
        writing?.cancel()
        writing = nil
        number += 1
        let now = files == nil ? [] : self.machines(), redacted = self.redacts(), tabs = self.recent(), number = self.number
        return Task { [files] in
            guard let files else { return }
            namesLeft = await !files.write(now, recent: tabs, number: number, always: always, redacted: redacted)
        }
    }
}

extension Messages {
    // MARK: Shared from other apps

    static let sharedExpired = "Items shared over a week ago were removed."
    static func sharedToRemoved(_ item: SharedItem) -> String {
        "\(item.title) \(item.isPlural ? "were" : "was") for a computer you removed, so \(item.isPlural ? "they're" : "it's") gone too."
    }
    static func sharedUnreadable(_ item: SharedItem) -> String {
        "Couldn't add \(item.files.count == 1 ? item.files[0].name : "what you shared") to a draft. Free up some space on this \(DeviceWord.current)."
    }
    static var sharedPickNotSaved: String { "Couldn't save that on this \(DeviceWord.current). Free up some space, then choose again." }
    static var sharedNotDeleted: String { "Couldn't delete that on this \(DeviceWord.current). Free up some space, then try again." }
    static var sharedNamesLeft: String { "The share sheet still shows your agents' names. Free up some space on this \(DeviceWord.current), then open \(Brand.appName) again." }
    static let sharedNobody = "No computer is connected. Try again once one is."
    static func sharedGone(_ item: SharedItem, _ why: ShareIntake.Gone) -> String {
        let name = item.target?.name ?? "The agent"
        return switch why {
        case .paneClosed: "The pane for \(sharedName(item)) closed."
        case .agentEnded: sharedWaits(item, "\(name) isn't running there any more.")
        case .unsure: sharedWaits(item, "\(name) may have been started again since.")
        case .unpicked: sharedWaits(item, "choose where \(item.isPlural ? "they go" : "it goes").")
        }
    }
    static func sharedWaits(_ item: SharedItem, _ why: String) -> String { "\(item.title) \(item.isPlural ? "wait" : "waits"): \(why)" }
    static func shared(_ items: [SharedItem]) -> String {
        let one = items.allSatisfy { $0.target?.id == items[0].target?.id }, name = items[0].target?.name ?? "the agent"
        guard items.count == 1 else { return one ? "What you shared is in \(name)'s draft." : "What you shared is in your agents' drafts." }
        return "\(items[0].title) \(items[0].isPlural ? "are" : "is") in \(name)'s draft."
    }
    private static func sharedName(_ item: SharedItem) -> String {
        item.files.isEmpty ? item.title.prefix(1).lowercased() + item.title.dropFirst() : item.title
    }
}
