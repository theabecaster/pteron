import Foundation
import Observation
import RexKit

/// A pane's comments on the changes in its folder, until they go into its Compose. They outlive the
/// sheet, the pane's view (`ComposeSlot.review`) and the app (`DraftStore`), with a comment that is
/// still being written.
@MainActor
@Observable
final class ChangesReview {
    /// What the comments were made on: a folder and what it is compared with.
    struct Place: Hashable, Codable, Sendable {
        private var root: Data
        private var scope: ChangesScope

        init(_ list: ChangeList) {
            root = ChangedFile.key(list.root)
            scope = list.scope
        }
    }

    struct Entry: Identifiable, Equatable, Codable, Sendable {
        var comment: ReviewComment
        /// To ask for the file again.
        var file: ChangedFile
        var id: UUID { comment.id }
    }

    /// A comment being written: a new one, or a change of one that is there.
    struct Unfinished: Equatable, Codable, Sendable {
        var entry: Entry
        var isNew: Bool

        var isBlank: Bool { entry.comment.text.allSatisfy(\.isWhitespace) }
    }

    /// Whom the comments are for: the agent in the pane when the first of them was written. They go
    /// to no other.
    enum Recipient: Equatable, Codable, Sendable {
        case agent(FrontProgram)
        /// None was there, or it wasn't known: they can only be copied.
        case nobody

        init(_ agent: FrontProgram?) { self = agent.map(Recipient.agent) ?? .nobody }
    }

    /// Nil while there is no comment.
    private(set) var recipient: Recipient?
    private var entries: [Place: [Entry]] = [:]
    private var unfinished: [Place: [Data: Unfinished]] = [:]
    /// When the person last changed a comment.
    @ObservationIgnored private var edited = Date.distantPast
    /// Something that is kept on disk changed. Set by its slot.
    @ObservationIgnored var changed: (() -> Void)?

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

    /// Changes of comments that are there, neither saved nor given up.
    func openEdits(_ place: Place) -> [Unfinished] {
        (unfinished[place] ?? [:]).values.filter { open in
            !open.isNew && entries[place]?.contains { $0.id == open.entry.id && $0.comment.text != open.entry.comment.text } == true
        }
    }

    // MARK: Writing

    /// `agent`: the one in the pane now, if that is known.
    func write(_ new: Unfinished?, _ place: Place, file path: String, agent: FrontProgram?) {
        unfinished[place, default: [:]][ChangedFile.key(path)] = new
        touched(agent)
    }

    /// The comment being written joins the others.
    func finish(_ place: Place, file path: String) {
        guard let done = unfinished(place, file: path), !done.isBlank else { return }
        unfinished[place]?[ChangedFile.key(path)] = nil
        join(done, place)
        touched(nil)
    }

    private func join(_ done: Unfinished, _ place: Place) {
        if let i = entries[place]?.firstIndex(where: { $0.id == done.entry.id }) {
            entries[place]?[i].comment.text = done.entry.comment.text
        } else if done.isNew {
            entries[place, default: []].append(done.entry)
        }
    }

    /// Takes comments out, with what was being changed in them.
    func remove(_ ids: Set<UUID>) {
        for place in entries.keys { entries[place]?.removeAll { ids.contains($0.id) } }
        for place in unfinished.keys { unfinished[place] = unfinished[place]?.filter { !ids.contains($0.value.entry.id) } }
        touched(nil)
    }

    func keep(_ id: UUID) {
        for place in entries.keys {
            if let i = entries[place]?.firstIndex(where: { $0.id == id }) { entries[place]?[i].comment.keep() }
        }
        touched(nil)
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
            unfinished[place]?[key] = open
        }
        changed?()
    }

    /// The person changed something. The first text says whom the comments are for, the last one
    /// that goes takes that along.
    private func touched(_ agent: FrontProgram?) {
        if isEmpty { recipient = nil } else if recipient == nil { recipient = Recipient(agent) }
        edited = Date()
        changed?()
    }

    /// Nothing is written: lines that are only selected are no comment.
    private var isEmpty: Bool {
        entries.values.allSatisfy(\.isEmpty) && unfinished.values.allSatisfy { $0.values.allSatisfy { $0.isNew && $0.isBlank } }
    }

    // MARK: On disk

    /// The review as `DraftStore` keeps it.
    struct Saved: Codable, Equatable, Sendable {
        struct Part: Codable, Equatable, Sendable {
            var place: Place
            var entries: [Entry]
            var unfinished: [Unfinished]
        }

        var parts: [Part]
        var recipient: Recipient
        var edited: Date
    }

    /// Nil when there is nothing to keep.
    var saved: Saved? {
        guard !isEmpty, let recipient else { return nil }
        let parts = Set(entries.keys).union(unfinished.keys).map { place in
            Saved.Part(place: place, entries: entries[place] ?? [],
                       unfinished: (unfinished[place] ?? [:]).values.filter { !($0.isNew && $0.isBlank) })
        }
        return Saved(parts: parts.filter { !$0.entries.isEmpty || !$0.unfinished.isEmpty }, recipient: recipient, edited: edited)
    }

    /// The review read from disk joins what was written meanwhile. Where they are not for the same
    /// agent, nobody knows whose they are now.
    func restore(_ saved: Saved) {
        recipient = isEmpty || recipient == saved.recipient ? saved.recipient : .nobody
        edited = max(edited, saved.edited)
        for part in saved.parts {
            entries[part.place, default: []] += part.entries
            for open in part.unfinished {
                let key = ChangedFile.key(open.entry.file.path)
                if unfinished[part.place]?[key]?.isBlank == false {
                    join(open, part.place)
                } else {
                    unfinished[part.place, default: [:]][key] = open
                }
            }
        }
        changed?()
    }
}
