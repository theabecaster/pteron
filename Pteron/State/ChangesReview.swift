import Foundation
import Observation
import RexKit

/// A pane's comments on the changes in its folder, until they go into its Compose. They outlive the
/// sheet and the pane's view (`ComposeSlot.review`), with a comment that is still being written.
@MainActor
@Observable
final class ChangesReview {
    /// What the comments were made on: a folder and what it is compared with.
    struct Place: Hashable {
        private var root: Data
        private var scope: ChangesScope

        init(_ list: ChangeList) {
            root = ChangedFile.key(list.root)
            scope = list.scope
        }
    }

    struct Entry: Identifiable, Equatable {
        var comment: ReviewComment
        /// To ask for the file again.
        var file: ChangedFile
        var id: UUID { comment.id }
    }

    /// A comment being written: a new one, or a change of one that is there.
    struct Unfinished: Equatable {
        var entry: Entry
        var isNew: Bool

        var isBlank: Bool { entry.comment.text.allSatisfy(\.isWhitespace) }
    }

    /// The agent in the pane when the first comment was made: they go to no other. Nil when there
    /// was none.
    private(set) var agent: AgentInstance?
    private var entries: [Place: [Entry]] = [:]
    private var unfinished: [Place: [Data: Unfinished]] = [:]

    // MARK: Reading

    /// By file, then by line: the order of the message.
    func comments(_ place: Place) -> [Entry] {
        (entries[place] ?? []).sorted {
            ($0.file.path, $0.comment.lines.first?.number ?? 0) < ($1.file.path, $1.comment.lines.first?.number ?? 0)
        }
    }

    func comments(_ place: Place, file path: String) -> [Entry] {
        comments(place).filter { ChangedFile.key($0.file.path) == ChangedFile.key(path) }
    }

    func unfinished(_ place: Place, file path: String) -> Unfinished? { unfinished[place]?[ChangedFile.key(path)] }

    // MARK: Writing

    func write(_ new: Unfinished?, _ place: Place, file path: String) {
        unfinished[place, default: [:]][ChangedFile.key(path)] = new
    }

    /// The comment being written joins the others. `agent`: the one in the pane now.
    func finish(_ place: Place, file path: String, agent now: AgentInstance?) {
        guard let done = unfinished(place, file: path), !done.isBlank else { return }
        write(nil, place, file: path)
        if entries.values.allSatisfy(\.isEmpty) { agent = now }
        if let i = entries[place]?.firstIndex(where: { $0.id == done.entry.id }) {
            entries[place]?[i].comment.text = done.entry.comment.text
        } else {
            entries[place, default: []].append(done.entry)
        }
    }

    func remove(_ ids: Set<UUID>) {
        for place in entries.keys { entries[place]?.removeAll { ids.contains($0.id) } }
    }

    func keep(_ id: UUID) {
        for place in entries.keys {
            if let i = entries[place]?.firstIndex(where: { $0.id == id }) { entries[place]?[i].comment.keep() }
        }
    }

    /// A file was read again: its comments move with their lines, or are marked. `diff` nil: it has
    /// no changes now.
    func refresh(_ place: Place, file path: String, diff: FileDiff?) {
        let key = ChangedFile.key(path)
        for i in entries[place]?.indices ?? 0..<0 where ChangedFile.key(entries[place]![i].file.path) == key {
            entries[place]![i].comment = entries[place]![i].comment.refreshed(diff: diff?.diff, stamp: diff?.stamp)
        }
        if var open = unfinished(place, file: path) {
            open.entry.comment = open.entry.comment.refreshed(diff: diff?.diff, stamp: diff?.stamp)
            write(open, place, file: path)
        }
    }
}
