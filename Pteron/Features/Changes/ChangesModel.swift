import Foundation
import Observation
import RexKit

/// What the Changes sheet shows: the list of a pane's changed files and one file's diff. It asks
/// for one thing at a time (`ChangesChannel`) and reads nothing again by itself, so what the user
/// reads never changes under them.
@MainActor
@Observable
final class ChangesModel {
    struct Facts: Equatable {
        var online: Bool
        var paneOpen: Bool
        /// Which agent is in the pane is known now.
        var agentKnown: Bool
        var agent: FrontProgram?
    }

    enum Phase: Equatable {
        case loading, ready
        case failed(ChangesProblem)
    }

    let computer: String
    let channel: ChangesChannel
    let review: ChangesReview
    /// The pane, which can move to another session while the sheet is up.
    private let pane: () -> (session: String, block: String)
    /// What is so now. Read by the views, which follow it.
    let facts: () -> Facts

    private(set) var scope = ChangesScope.uncommitted
    /// The branch "Since" compares with, as last heard: a list that can't be read doesn't take the
    /// choice away.
    private(set) var base: String?
    private(set) var list: ChangeList?
    /// How reading the list goes. A list from before stays on screen meanwhile.
    private(set) var listPhase = Phase.loading
    /// The file on screen.
    private(set) var file: ChangedFile?
    private(set) var diff: FileDiff?
    private(set) var filePhase = Phase.loading
    /// What the file on screen was opened in: under another list it is no file of it.
    private var filePlace: ChangesReview.Place?

    /// The comments are being checked before they go.
    private(set) var isHanding = false
    /// The comments whose lines changed are up.
    var showsChanged = false
    /// Puts the comments into the pane's Compose for that agent.
    @ObservationIgnored var add: (String, FrontProgram) -> ComposeIntake.Handed = { _, _ in .notReady }
    @ObservationIgnored var copy: (String) -> Void = { _ in }
    /// Says what happened, over the sheet.
    @ObservationIgnored var say: (String) -> Void = { _ in }

    /// Counts what was asked for: an answer to anything older is dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private(set) var work: Task<Void, Never>?
    /// The list has to be read, or read to its end, once the file is there.
    @ObservationIgnored private var listIsDue = false

    init(computer: String, channel: ChangesChannel, review: ChangesReview, pane: @escaping () -> (session: String, block: String), facts: @escaping () -> Facts) {
        self.computer = computer
        self.channel = channel
        self.review = review
        self.pane = pane
        self.facts = facts
    }

    // MARK: What the user asks for

    /// Reads the list from its start.
    func load() {
        listPhase = .loading
        listIsDue = true
        run { await $0.finishList($1) }
    }

    func choose(_ new: ChangesScope) {
        guard new != scope else { return }
        scope = new
        list = nil
        (file, diff) = (nil, nil)
        load()
    }

    /// Opens a file, or reads the one on screen again.
    func open(_ new: ChangedFile) {
        guard new.canOpen, list != nil else { return }
        if new.id != file?.id || filePlace != place { diff = nil }
        file = new
        filePlace = place
        filePhase = .loading
        run {
            await $0.readFile(new, $1)
            await $0.finishList($1)
        }
    }

    func closeFile() {
        guard file != nil else { return }
        file = nil
        diff = nil
        run { await $0.finishList($1) }
    }

    /// The file before (-1) or after (1) the one on screen, of those that open.
    func neighbor(_ step: Int) -> ChangedFile? {
        guard filePlace == place, let files = list?.files, let file, var i = files.firstIndex(where: { $0.id == file.id }) else { return nil }
        repeat { i += step } while files.indices.contains(i) && !files[i].canOpen
        return files.indices.contains(i) ? files[i] : nil
    }

    /// The connection is back: what it cut off is asked for again, and nothing else.
    func reconnected() {
        if let file, filePhase == .failed(.lost) {
            open(file)
        } else if listPhase == .failed(.lost) {
            load()
        }
    }

    func stop() {
        generation += 1
        isHanding = false
        work?.cancel()
    }

    // MARK: Comments

    private var place: ChangesReview.Place? { list.map(ChangesReview.Place.init) }

    /// All comments on what the list shows.
    var comments: [ChangesReview.Entry] { place.map { review.comments($0) } ?? [] }
    func comments(on file: ChangedFile) -> [ChangesReview.Entry] { place.map { review.comments($0, file: file.path) } ?? [] }

    /// The comment being written in the file on screen.
    var unfinished: ChangesReview.Unfinished? {
        guard let place, let file, filePlace == place else { return nil }
        return review.unfinished(place, file: file.path)
    }

    /// The lines it is about, in the diff on screen.
    var selection: ClosedRange<Int>? { diff.flatMap { unfinished?.entry.comment.rows(in: $0.diff) } }

    /// The user selected lines, which starts a comment, or cleared them. While there is text the
    /// selection stays as it is: a stray tap must not move a comment to another line.
    func select(_ rows: ClosedRange<Int>?) {
        guard let place, let file, let diff, filePlace == place else { return }
        if let now = unfinished, !now.isNew || !now.isBlank { return }
        let comment = rows.flatMap { ReviewComment(path: file.path, stamp: diff.stamp, diff: diff.diff, rows: $0, text: "") }
        review.write(comment.map { .init(entry: .init(comment: $0, file: file), isNew: true) }, place, file: file.path, agent: facts().agent)
    }

    func edit(_ id: UUID) {
        guard let place, let file, filePlace == place, unfinished?.isBlank != false, let entry = comments(on: file).first(where: { $0.id == id }) else { return }
        review.write(.init(entry: entry, isNew: false), place, file: file.path, agent: facts().agent)
    }

    func write(_ text: String) {
        guard let place, let file, var now = unfinished else { return }
        now.entry.comment.text = text
        review.write(now, place, file: file.path, agent: facts().agent)
    }

    func cancelComment() {
        if unfinished != nil, let place, let file { review.write(nil, place, file: file.path, agent: nil) }
    }

    func finishComment() {
        if unfinished != nil, let place, let file { review.finish(place, file: file.path) }
    }

    /// Deletes the comment that is being changed.
    func deleteComment() {
        guard let now = unfinished else { return }
        review.remove([now.entry.id])
    }

    /// Whether the comments can go to the agent they were made for. If not they can be copied.
    var reachesAgent: Bool { agentToReach != nil }

    private var agentToReach: FrontProgram? {
        guard let now = facts().agent, comments.allSatisfy({ !$0.comment.isSent || $0.agent == now }) else { return nil }
        return now
    }

    /// Reads every commented file once more, then hands the comments to Compose or the clipboard.
    /// Nothing goes when a file can't be read, or when lines turn out to have changed: the user
    /// looks at those first.
    func handOver() {
        guard !hasOpenEdit() else { return }
        let agent = agentToReach
        run {
            await $0.handOver(to: agent, $1)
            guard $1 == $0.generation else { return }
            $0.isHanding = false
            // This took the turn of a file that was being read.
            if let file = $0.file, $0.filePhase == .loading { await $0.readFile(file, $1) }
            await $0.finishList($1)
        }
        isHanding = true
    }

    /// A change of a comment that isn't saved: neither text of it goes before the person decides.
    /// Where its file is no longer in the list, nobody can get to it: the change is saved, and the
    /// comment waits under "Changed Lines", as its lines are gone.
    private func hasOpenEdit() -> Bool {
        guard let place, let list else { return false }
        let listed = Set(list.files.filter(\.canOpen).map { ChangedFile.key($0.path) })
        if list.next == nil {
            for open in review.openEdits(place) where !listed.contains(ChangedFile.key(open.entry.file.path)) && !open.isBlank {
                review.finish(place, file: open.entry.file.path)
            }
        }
        guard let open = review.openEdits(place).first(where: { listed.contains(ChangedFile.key($0.entry.file.path)) }) else { return false }
        say("Save or cancel your change to the comment on \(ChangesCopy.name(DirPath.name(open.entry.file.path))) first.")
        return true
    }

    /// `agent` nil: to the clipboard.
    private func handOver(to agent: FrontProgram?, _ now: Int) async {
        let sent = Set(comments.filter(\.comment.isSent).map(\.id))
        var read = Set<Data>()
        for entry in comments where read.insert(ChangedFile.key(entry.file.path)).inserted {
            let answer = await fetch(entry.file)
            guard now == generation, let answer else { return }
            switch answer {
            case .success(let new): took(new, of: entry.file)
            case .failure(.computer(.gone)): took(nil, of: entry.file)
            case .failure(let problem): return say(ChangesCopy.problem(problem, computer: computer))
            }
        }
        guard !hasOpenEdit() else { return }
        // One written meanwhile stays: its file wasn't read again.
        let going = comments.filter { $0.comment.isSent && sent.contains($0.id) }
        guard going.count == sent.count else {
            showsChanged = true
            return
        }
        guard let list, let text = ReviewMessage.text(folder: ChangesCopy.folder(list), comments: going.map(\.comment)) else { return }
        guard let agent else {
            copy(text)
            return say("Copied \(ChangesCopy.count(going.count, "comment")).")
        }
        guard agentToReach == agent else { return say(ChangesCopy.agentGone) }
        switch add(text, agent) {
        case .added: review.remove(sent)
        case .notReady: say("Couldn't add the comments. Try again in a moment.")
        case .otherAgent: say("Compose holds a message for another agent. Send it or clear it first.")
        }
    }

    // MARK: Reading

    private func run(_ body: @escaping @MainActor (ChangesModel, Int) async -> Void) {
        stop()
        let now = generation
        work = Task { [weak self] in
            if let self { await body(self, now) }
        }
    }

    /// Reads the list, or what is missing of it. Its pages show as they come, but never a shorter
    /// list than the one on screen.
    private func finishList(_ now: Int) async {
        guard now == generation, listIsDue else { return }
        var made = listPhase == .ready ? list : nil
        var starts = 0
        while now == generation {
            let answer: Result<ChangeList, ChangesProblem>?
            if let from = made, let next = from.next {
                answer = await page(from, offset: next)
            } else {
                starts += 1
                answer = await page(nil, offset: 0)
            }
            guard now == generation, let answer else { return }
            switch answer {
            case .success(let new):
                made = new
                if new.next == nil || new.files.count >= list?.files.count ?? 0 {
                    show(new)
                    if let name = new.base { base = name }
                }
                listPhase = .ready
                guard new.next == nil else { continue }
                listIsDue = false
                return
            case .failure(.computer(.stale)) where starts < 4:
                made = nil  // It changed between two pages.
            case .failure(let problem):
                listPhase = .failed(problem)
                listIsDue = false
                return
            }
        }
    }

    /// The list on screen. A file of another repository goes with its list: nothing on screen may
    /// take a comment for a file that only has the same name.
    private func show(_ new: ChangeList) {
        list = new
        guard file != nil, filePlace != place else { return }
        diff = nil
        filePhase = .failed(.moved)
    }

    /// `from` with its next page, or the first page.
    private func page(_ from: ChangeList?, offset: Int) async -> Result<ChangeList, ChangesProblem>? {
        let pane = pane()
        let args = from?.nextArguments(session: pane.session, block: pane.block)
            ?? ChangeList.arguments(session: pane.session, block: pane.block, scope: scope)
        switch await channel.ask(ChangeList.action, args) {
        case .success(let o)?:
            let reply = Reply(o: o)
            guard let new = await Task.detached(operation: { ChangeList(reply.o, offset: offset) }).value else { return .failure(.unreadable) }
            guard var all = from else { return .success(new) }
            return all.append(new) ? .success(all) : .failure(.computer(.stale))
        case .failure(let problem)?:
            return .failure(problem)
        case nil:
            return nil
        }
    }

    private func readFile(_ wanted: ChangedFile, _ now: Int) async {
        let answer = await fetch(wanted)
        guard now == generation, let answer else { return }
        switch answer {
        case .success(let new): took(new, of: wanted)
        case .failure(.computer(.gone)): took(nil, of: wanted)
        case .failure(let problem): filePhase = .failed(problem)
        }
    }

    /// A file as it is now, for its comments and, when it is the one on screen, for the screen.
    private func took(_ new: FileDiff?, of wanted: ChangedFile) {
        if let place { review.refresh(place, file: wanted.path, diff: new) }
        guard file?.id == wanted.id, filePlace == place else { return }
        diff = new
        filePhase = new == nil ? .failed(.computer(.gone)) : .ready
    }

    /// The file's diff as it is now. When the commit or the branch moved on since the list, the
    /// list is read again and the file asked for once more.
    private func fetch(_ wanted: ChangedFile) async -> Result<FileDiff, ChangesProblem>? {
        for again in [false, true] {
            guard let list, let args = FileDiff.arguments(wanted, in: list) else { return .failure(.unreadable) }
            switch await channel.ask(FileDiff.action, args) {
            case .success(let o)?:
                let reply = Reply(o: o)
                let new = await Task.detached(priority: .userInitiated) { FileDiff(reply.o) }.value
                // Some other file's lines must never show under this name.
                guard let new, ChangedFile.key(new.path) == ChangedFile.key(wanted.path) else { return .failure(.unreadable) }
                return .success(new)
            case .failure(.computer(.stale))? where !again:
                switch await page(nil, offset: 0) {
                case .success(let first)?:
                    guard !Task.isCancelled, first.scope == scope else { return nil }
                    // Another repository may have a file of that name too.
                    guard ChangedFile.key(first.root) == ChangedFile.key(list.root) else {
                        listIsDue = true
                        listPhase = .loading
                        return .failure(.moved)
                    }
                    self.list = first
                    listPhase = .ready
                    listIsDue = first.next != nil
                case .failure(let problem)?:
                    return .failure(problem)
                case nil:
                    return nil
                }
            case .failure(let problem)?:
                if problem == .computer(.gone) {
                    listIsDue = true
                    listPhase = .loading
                }
                return .failure(problem)
            case nil:
                return nil
            }
        }
        return .failure(.computer(.stale))
    }

    /// A reply on its way to be read off the main thread.
    // `@unchecked`: `o` is an immutable JSON value (see `DecodedJSON`).
    private struct Reply: @unchecked Sendable {
        let o: JSONObject
    }
}
