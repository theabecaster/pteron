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
    }

    enum Phase: Equatable {
        case loading, ready
        case failed(ChangesProblem)
    }

    let computer: String
    let channel: ChangesChannel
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

    /// Counts what was asked for: an answer to anything older is dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private(set) var work: Task<Void, Never>?
    /// The list has to be read, or read to its end, once the file is there.
    @ObservationIgnored private var listIsDue = false

    init(computer: String, channel: ChangesChannel, pane: @escaping () -> (session: String, block: String), facts: @escaping () -> Facts) {
        self.computer = computer
        self.channel = channel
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
        load()
    }

    /// Opens a file, or reads the one on screen again.
    func open(_ new: ChangedFile) {
        guard new.canOpen, list != nil else { return }
        if new.id != file?.id { diff = nil }
        file = new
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
        guard let files = list?.files, let file, var i = files.firstIndex(where: { $0.id == file.id }) else { return nil }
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
        work?.cancel()
    }

    // MARK: Reading

    private func run(_ body: @escaping @MainActor (ChangesModel, Int) async -> Void) {
        generation += 1
        work?.cancel()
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
                    list = new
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
        case .success(let new):
            diff = new
            filePhase = .ready
        case .failure(let problem):
            if problem == .computer(.gone) { diff = nil }
            filePhase = .failed(problem)
        }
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
