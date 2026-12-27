import Foundation
import GlanceModel
import RexKit

/// What the Changes sheet says.
enum ChangesCopy {
    static func problem(_ p: ChangesProblem, computer: String) -> String {
        switch p {
        case .lost: "Couldn't reach \(Brand.beaconName) on \(computer)."
        case .outdated: "\(Brand.beaconName) on \(computer) is too old for this. Update it in Settings → Notifications."
        case .moved: "This pane is in another repository now."
        case .unreadable, .computer(.failed), .computer(.badRequest): "Couldn't read these changes."
        case .outside: "This repository uses files outside its own folder, so its changes can't be read."
        case .partialClone: "This repository is a partial clone. Reading its changes needs a newer Git on \(computer)."
        case .computer(.notRegistered): "Turn on notifications for \(computer) in Settings to see changes here."
        case .computer(.noFolder): "Couldn't tell which folder this pane is in."
        case .computer(.notRepository): "This folder isn't in a Git repository."
        case .computer(.notYours): "This repository belongs to another user of \(computer)."
        case .computer(.denied):
            "\(Brand.beaconName) isn't allowed to read this folder. Allow it on \(computer) in System Settings → Privacy & Security."
        case .computer(.noBase): "There is no other branch to compare with."
        case .computer(.stale): "The files keep changing. Try again in a moment."
        case .computer(.gone): "This file has no changes now."
        case .computer(.tooLarge): "This repository is too large to show here."
        case .computer(.busy): "\(computer) is busy. Try again in a moment."
        case .computer(.timedOut): "\(computer) took too long to read these changes."
        }
    }

    /// What the message to the agent calls the changes.
    static func folder(_ list: ChangeList) -> String {
        list.scope == .branch ? "\(list.root) since \(list.base ?? "the base")" : list.root
    }

    static let agentGone = "The agent these comments are for isn't running here now."

    /// Why the comments can't go to the agent in the pane now. Nil when they can, or when there is
    /// no agent and never was one.
    static func onlyCopied(_ comments: [ChangesReview.Entry], now: FrontProgram?) -> String? {
        let others = comments.filter { $0.agent != now }
        if others.isEmpty { return nil }
        if others.count == comments.count, others.allSatisfy({ $0.agent != nil }) { return agentGone }
        return "Not all of these comments were written for the agent here now, so you can only copy them."
    }

    /// "Lines 4–6", by the numbers the message has.
    static func lines(_ c: ReviewComment) -> String {
        let new = c.lines.compactMap(\.new), numbers = new.isEmpty ? c.lines.compactMap(\.old) : new
        guard let first = numbers.first, let last = numbers.last else { return "" }
        let what = new.isEmpty ? "Removed line" : "Line"
        return first == last ? "\(what) \(first)" : "\(what)s \(first)–\(last)"
    }

    /// There is no file in the list. "No changes" only where nothing was left out (`left`).
    static func empty(_ list: ChangeList) -> String {
        guard left(list).isEmpty else { return "No changes in what could be read." }
        return list.scope == .branch ? "No changes since \(name(list.base ?? "the other branch"))." : "No uncommitted changes."
    }

    static func summary(_ list: ChangeList) -> String {
        "\(count(list.total, "file")), +\(list.added.formatted()) −\(list.removed.formatted())"
    }

    /// What the list leaves out, a sentence each.
    static func left(_ list: ChangeList) -> [String] {
        var out: [String] = []
        if list.isTruncated, list.next == nil { out.append("Showing the first \(list.files.count.formatted()) files.") }
        if !list.hasUntracked { out.append("New files are left out: the ignore rules couldn't be read.") }
        if !list.submodules.isEmpty {
            out.append("Changes inside submodules aren't shown: \(list.submodules.map(name).joined(separator: ", ")).")
        }
        return out
    }

    /// The word a row has beside its counts, or in their place.
    static func word(_ f: ChangedFile) -> String? {
        let kind: String? = switch f.kind {
        case .modified: nil
        case .new: "New"
        case .deleted: "Deleted"
        case .renamed: "Renamed"
        case .conflict: "Conflict"
        case .submodule: "Submodule"
        case .link: "Link"
        case .type: "New Type"
        case .stagedOnly: "Staged Only"
        case .repository: "Repository"
        case .other: "Changed"
        }
        let why: String? = f.filter != nil ? "Not Shown" : f.isBinary ? "Binary" : f.isLarge ? "Large" : f.oldMode != nil ? "Mode" : nil
        let words = [kind, why].compactMap { $0 }
        return words.isEmpty ? nil : words.joined(separator: ", ")
    }

    /// What there is to know about a file besides its lines.
    static func facts(_ d: FileDiff) -> [String] {
        var out: [String] = []
        switch d.kind {
        case .renamed: if let old = d.oldPath { out.append("Renamed from \(name(old)).") }
        case .stagedOnly: out.append("These changes are staged. The file itself is as in the last commit.")
        case .conflict: out.append("This file is in conflict.")
        case .submodule: out.append("This submodule moved to another commit.")
        case .type: out.append("A file became a link, or a link a file.")
        case .deleted: if d.diff.lines.isEmpty { out.append("This file was deleted.") }
        case .new: if d.diff.lines.isEmpty, !d.isBinary, !d.isLarge, d.filter == nil { out.append("This new file is empty.") }
        case .modified, .link, .repository, .other: break
        }
        if let old = d.oldMode, let new = d.newMode, old != new {
            switch (old, new) {
            case ("100644", "100755"): out.append("It can now be run as a program.")
            case ("100755", "100644"): out.append("It can no longer be run as a program.")
            default: out.append("Its mode changed from \(old) to \(new).")
            }
        }
        if let filter = d.filter {
            out.append(filter == "lfs" ? "Stored with Git LFS, so its lines aren't shown." : "It goes through the Git filter \(name(filter)), so its lines aren't shown.")
        } else if d.isLarge {
            out.append("This file is too large to show.")
        } else if d.isBinary {
            out.append("This file isn't text.")
        }
        if out.isEmpty, d.diff.lines.isEmpty { out.append("There are no lines to show.") }
        return out
    }

    static let cut = "This diff is too long to show whole."

    /// A name as the computer gave it, with what could hide in it made visible.
    static func name(_ s: String) -> String { VisibleText.clean(s) }

    static func count(_ n: Int, _ thing: String) -> String { "\(n.formatted()) \(thing)\(n == 1 ? "" : "s")" }

    static func rowLabel(_ f: ChangedFile) -> String {
        var out = [name(f.path)]
        if let word = word(f) { out.append(word) }
        if let n = f.added { out.append("\(count(n, "line")) added") }
        if let n = f.removed { out.append("\(count(n, "line")) removed") }
        return out.joined(separator: ", ")
    }
}
