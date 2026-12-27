import Foundation
import GlanceModel
import RexKit

/// Puts what was shared from other apps into the drafts of the agents it was shared to
/// (docs/architecture.md, Share to Pteron). It never sends, and shows no pane by itself.
///
/// An item stays in the App Group until the draft that holds it is on disk, and a draft takes an
/// item once, by its id: whenever the app ends, nothing is lost and nothing is there twice.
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

    var place: (ShareTargets.Row) -> Place = { _ in .unknown }
    enum Gone {
        case paneClosed
        /// Another program is in the pane, or none.
        case agentEnded
    }

    /// Puts a pane on screen. False when it can't be.
    var show: (TerminalHostPool.Key) -> Bool = { _ in false }
    /// Asks the person which agent gets an item instead: `send` or `delete` is the answer.
    var ask: (SharedItem) -> Void = { _ in }
    /// The computers and their agents, and the tabs shown last: what the share sheet lists.
    var machines: () -> [ShareTargets.Machine] = { [] }
    var recent: () -> [String] = { [] }

    private let files: ShareFiles?
    private let compose: ComposeIntake
    private let say: @MainActor (String, Notice.Action?) -> Void

    /// `files` nil: nothing is shared with this launch (tests, test launches).
    init(files: ShareFiles?, compose: ComposeIntake,
         say: @escaping @MainActor (String, Notice.Action?) -> Void = { Notice.shared.show($0, style: .neutral, action: $1) }) {
        self.files = files
        self.compose = compose
        self.say = say
    }

    // MARK: What waits

    private(set) var waiting: [SharedItem] = []
    /// Items the person was told of that couldn't be added. Told again at the next return.
    private var told: Set<UUID> = []
    private var lookDue = false
    private var again = false
    private(set) var work: Task<Void, Never>?

    /// The app came to the front, or something was shared beside it. `returned`: from the background.
    func look(returned: Bool = false) {
        if returned { told = [] }
        lookDue = true
        check()
    }

    /// A computer's agents were read, or one of them changed.
    func check() {
        guard files != nil, lookDue || !waiting.isEmpty else { return }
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

    /// The person picked another agent for an item whose own is gone.
    func send(_ id: UUID, to row: ShareTargets.Row) {
        guard let i = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting[i].target = row
        told.remove(id)
        check()
    }

    /// The person doesn't want it any more.
    func delete(_ id: UUID) {
        waiting.removeAll { $0.id == id }
        Task { await files?.remove(id) }
    }

    private func run() async {
        // Before the phone's first unlock neither the drafts nor the items can be read.
        guard let files, await compose.ready() else { return }
        var news: [String] = []
        if lookDue {
            lookDue = false
            let found = await files.look()
            // One the person picked another agent for keeps it.
            let picked = Dictionary(waiting.map { ($0.id, $0.target) }, uniquingKeysWith: { $1 })
            waiting = found.items.map { item in
                var item = item
                item.target = picked[item.id] ?? item.target
                return item
            }
            if found.expired { news.append(Messages.sharedExpired) }
        }
        var added: [SharedItem] = [], gone: SharedItem?
        for item in waiting where !compose.taken.contains(item.id) {
            switch place(item.target) {
            case .unknown:
                continue
            case .removed:
                waiting.removeAll { $0.id == item.id }
                await files.remove(item.id)
                news.append(Messages.sharedToRemoved(item))
            case .gone(let why):
                guard gone == nil, told.insert(item.id).inserted else { continue }
                gone = item
                news.append(why == .paneClosed ? Messages.sharedPaneClosed(item) : Messages.sharedAgentGone(item))
            case .here:
                guard !told.contains(item.id) else { continue }
                if await add(item, from: files) { added.append(item) }
            }
        }
        await letGo(files)
        if !added.isEmpty { news.append(Messages.shared(added)) }
        guard !news.isEmpty else { return }
        say(news.joined(separator: " "), gone.map(choose) ?? showing(added))
    }

    /// False when it couldn't be added, and it goes on waiting.
    private func add(_ item: SharedItem, from files: ShareFiles) async -> Bool {
        guard let copies = await files.copies(of: item) else {
            told.insert(item.id)
            say(Messages.sharedUnreadable(item), nil)
            return false
        }
        // The pane may have closed, or its tab moved, while the files were copied.
        guard case .here(let key) = place(item.target) else {
            FileStaging.discard(copies)
            again = true
            return false
        }
        let pieces = item.texts.map(DraftPiece.text) + copies.map(DraftPiece.file)
        if compose.add(DraftItem(id: item.id, pieces: pieces), to: key, show: .whenReached) { return true }
        // Too much for the draft, which a notice said.
        FileStaging.discard(copies)
        told.insert(item.id)
        return false
    }

    /// Removes the items whose drafts are on disk. The others stay, also when the disk is full.
    private func letGo(_ files: ShareFiles) async {
        guard waiting.contains(where: { compose.taken.contains($0.id) }) else { return }
        await compose.flush()
        for item in waiting where compose.saved.contains(item.id) {
            await files.remove(item.id)
            waiting.removeAll { $0.id == item.id }
        }
    }

    private func choose(_ item: SharedItem) -> Notice.Action {
        Notice.Action(title: "Choose Agent") { [weak self] in self?.ask(item) }
    }

    /// Show Pane, where everything went to one agent.
    private func showing(_ items: [SharedItem]) -> Notice.Action? {
        guard let item = items.last, items.allSatisfy({ $0.target.id == item.target.id }) else { return nil }
        return Notice.Action(title: "Show Pane") { [weak self] in
            guard let self else { return }
            guard case .here(let key) = self.place(item.target), self.show(key) else { return self.say(Messages.paneClosed, nil) }
            // It is there already: this opens Compose on it.
            self.compose.add(DraftItem(id: item.id, pieces: []), to: key, show: .open)
        }
    }

    // MARK: The agents to pick from

    static let writeDelay: Duration = .seconds(2)
    private var writing: Task<Void, Never>?
    private var number = 0

    /// Who runs where changed: the list is written soon, for a share beside the app.
    func agentsChanged() {
        guard files != nil, writing == nil else { return }
        writing = Task {
            try? await Task.sleep(for: Self.writeDelay)
            guard !Task.isCancelled else { return }
            writing = nil
            await write().value
        }
    }

    /// Writes the list as it is at this call. As the app leaves the front this comes before its
    /// connections are told, after which nothing is known any more.
    @discardableResult
    func write() -> Task<Void, Never> {
        writing?.cancel()
        writing = nil
        number += 1
        let now = files == nil ? [] : self.machines(), tabs = self.recent(), number = self.number
        return Task { [files] in
            guard let files else { return }
            await files.write(now, recent: tabs, number: number)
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
    static func sharedPaneClosed(_ item: SharedItem) -> String { "The pane for \(sharedName(item)) closed." }
    static func sharedAgentGone(_ item: SharedItem) -> String {
        "\(item.title) \(item.isPlural ? "wait" : "waits"): \(item.target.name) isn't running there any more."
    }
    static func shared(_ items: [SharedItem]) -> String {
        let one = items.allSatisfy { $0.target.id == items[0].target.id }
        guard items.count == 1 else { return one ? "What you shared is in \(items[0].target.name)'s draft." : "What you shared is in your agents' drafts." }
        return "\(items[0].title) \(items[0].isPlural ? "are" : "is") in \(items[0].target.name)'s draft."
    }
    private static func sharedName(_ item: SharedItem) -> String {
        item.files.isEmpty ? item.title.prefix(1).lowercased() + item.title.dropFirst() : item.title
    }
}
