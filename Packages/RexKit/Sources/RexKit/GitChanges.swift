import Foundation

/// What a pane's Git changes are compared with.
public enum ChangesScope: String, Codable, Sendable {
    /// The last commit with the files on disk.
    case uncommitted
    /// Where the branch left its base with the files on disk.
    case branch
}

/// What happened to a file.
public enum ChangeKind: String, Codable, Sendable {
    case modified, new, deleted, renamed, conflict, submodule, link, type
    /// Staged, but the file on disk is as in the last commit.
    case stagedOnly = "staged_only"
    /// Another repository inside this one, which Git doesn't track.
    case repository
    /// A kind this app doesn't know: the file changed.
    case other

    init(_ o: JSONObject) { self = o.str("kind").flatMap(ChangeKind.init(rawValue:)) ?? .other }
}

/// One file of a `ChangeList`.
public struct ChangedFile: Equatable, Codable, Sendable, Identifiable {
    /// Relative to the list's `root`, with `/` between folders.
    public var path: String
    /// Where a renamed file was.
    public var oldPath: String?
    /// False when `path` only resembles the name, which is no text or has a control character.
    public var isPathExact: Bool
    public var kind: ChangeKind
    /// Lines added and removed. Nil when they weren't counted.
    public var added: Int?
    public var removed: Int?
    public var isBinary: Bool
    public var isLarge: Bool
    /// The Git filter the file goes through (`lfs`). The computer never runs one, so it shows nothing.
    public var filter: String?
    /// Both only when they differ.
    public var oldMode: String?
    public var newMode: String?

    /// Where the file is in its list, when `path` only resembles its name: two such names can
    /// read the same.
    fileprivate(set) var place: Int?

    /// Which file it is: by the bytes of its name, since Swift takes two spellings of é for one
    /// and a file system may not.
    public struct ID: Hashable, Sendable {
        var path: Data
        var kind: ChangeKind
        var place: Int?
    }
    public var id: ID { ID(path: Self.key(path), kind: kind, place: place) }

    /// What to know a file by, for the same reason.
    public static func key(_ path: String) -> Data { Data(path.utf8) }

    /// Whether `git_diff` can be asked about it.
    public var canOpen: Bool { isPathExact && kind != .repository }

    init?(_ o: JSONObject) {
        guard let path = o.str("path"), !path.isEmpty else { return nil }
        self.path = path
        oldPath = o.str("old_path")
        isPathExact = o.bool("path_exact") ?? true
        kind = ChangeKind(o)
        added = o.int("added")
        removed = o.int("removed")
        isBinary = o.bool("binary") ?? false
        isLarge = o.bool("large") ?? false
        filter = o.str("filter")
        oldMode = o.str("old_mode")
        newMode = o.str("new_mode")
    }
}

/// The files that changed in a pane's repository, as the computer's Beacon lists them
/// (`git_changes`), one page after the other.
public struct ChangeList: Equatable, Sendable {
    public static let action = "git_changes"
    /// The most files the computer lists.
    static let longest = 1000

    /// The top folder of the working tree.
    public var root: String
    /// Nil when no branch is checked out.
    public var branch: String?
    /// The branch `ChangesScope.branch` compares with. Nil when there is none.
    public var base: String?
    public var scope: ChangesScope
    /// Names what is compared. A file is asked for with it, so it can't come from another comparison.
    public var comparison: String
    /// Names this exact list, for its next page.
    public var list: String
    public private(set) var files: [ChangedFile]
    /// Of the whole list, whatever `files` holds so far.
    public var total: Int
    public var added: Int
    public var removed: Int
    /// Where this page starts in the whole list.
    private var offset: Int
    /// Where the next page starts. Nil after the last one.
    public private(set) var next: Int?
    /// There are more files than the computer lists.
    public var isTruncated: Bool
    /// False when the ignore rules couldn't be read, so new files are missing.
    public var hasUntracked: Bool
    /// Submodules, inside which nothing was looked at.
    public var submodules: [String]

    /// Nil when the reply can't be read whole: a list that lacks a file would hide a change.
    /// - Parameter offset: where the page starts that was asked for.
    public init?(_ o: JSONObject, offset: Int = 0) {
        guard let root = o.str("root"), let scope = o.str("scope").flatMap(ChangesScope.init(rawValue:)),
              let comparison = o.str("comparison"), let list = o.str("list"), let total = o.int("total"),
              let raw = o["files"] as? [Any] else { return nil }
        files = raw.compactMap { ($0 as? JSONObject).flatMap(ChangedFile.init) }
        guard files.count == raw.count else { return nil }
        for i in files.indices where !files[i].isPathExact { files[i].place = offset + i }
        self.offset = offset
        self.root = root
        self.scope = scope
        self.comparison = comparison
        self.list = list
        self.total = total
        branch = o.str("branch")
        base = o.obj("base")?.str("name")
        added = o.int("added") ?? 0
        removed = o.int("removed") ?? 0
        next = o.int("next")
        isTruncated = o.bool("truncated") ?? false
        hasUntracked = o.bool("untracked") ?? true
        submodules = o["submodules"] as? [String] ?? []
        // Every file is on some page: the next starts where this one ends, and the last one ends
        // at the total, or at the most the computer lists.
        let end = offset + files.count, listed = min(total, Self.longest)
        guard isTruncated == (total > Self.longest), next.map({ $0 == end && !files.isEmpty && end < listed }) ?? (end == listed) else { return nil }
    }

    /// Adds the page that was asked for with `nextArguments`. False, and nothing changes, when it
    /// is of another list or doesn't follow.
    public mutating func append(_ page: ChangeList) -> Bool {
        guard let next, page.offset == next, page.list == list, page.comparison == comparison,
              page.total == total, page.isTruncated == isTruncated else { return false }
        files += page.files
        self.next = page.next
        return true
    }

    public static func arguments(session: String, block: String, scope: ChangesScope) -> JSONObject {
        ["session": session, "block": block, "scope": scope.rawValue]
    }

    /// The arguments for the next page. Nil after the last one.
    public func nextArguments(session: String, block: String) -> JSONObject? {
        guard let next else { return nil }
        return Self.arguments(session: session, block: block, scope: scope)
            .merging(["offset": next, "list": list]) { $1 }
    }
}

/// One file's changes (`git_diff`), read into lines.
public struct FileDiff: Equatable, Sendable {
    public static let action = "git_diff"

    public var path: String
    public var oldPath: String?
    public var kind: ChangeKind
    /// Nil for a new file.
    public var oldMode: String?
    /// Nil for a deleted file.
    public var newMode: String?
    public var added: Int?
    public var removed: Int?
    public var isBinary: Bool
    public var isLarge: Bool
    public var filter: String?
    /// Empty when there is a fact and no text: a changed mode, an empty file, a plain rename, or a
    /// file that is binary, large or filtered.
    public var diff: ParsedDiff
    /// Changes with any change of the whole diff, also in what was cut or couldn't be shown.
    public var stamp: String

    /// Nil when the patch doesn't add up. Parses the patch, so it belongs off the main thread.
    public init?(_ o: JSONObject) {
        guard let path = o.str("path"), let patch = o.str("patch"), let stamp = o.text("stamp") else { return nil }
        // A flag that is missing counts as set: comments are made only where the lines are certain.
        guard let diff = DiffParser.parse(patch, truncated: o.bool("truncated") ?? true, inexact: o.bool("inexact") ?? true)
        else { return nil }
        self.path = path
        self.diff = diff
        self.stamp = stamp
        oldPath = o.str("old_path")
        kind = ChangeKind(o)
        oldMode = o.str("old_mode")
        newMode = o.str("new_mode")
        added = o.int("added")
        removed = o.int("removed")
        isBinary = o.bool("binary") ?? false
        isLarge = o.bool("large") ?? false
        filter = o.str("filter")
    }

    /// Asks for `file` as `list` compared it. Nil for a file that can't be opened.
    public static func arguments(_ file: ChangedFile, in list: ChangeList) -> JSONObject? {
        guard file.canOpen else { return nil }
        var args: JSONObject = ["root": list.root, "comparison": list.comparison, "scope": list.scope.rawValue, "path": file.path]
        args["old_path"] = file.oldPath
        return args
    }
}

/// Why the computer gave no changes: the `code` of the action's error. A code that isn't here says
/// nothing more than `failed`.
public enum ChangesFailure: String, Error, Sendable {
    case notRegistered = "not_registered"
    case noFolder = "no_folder"
    case notRepository = "not_repository"
    case notYours = "not_yours"
    case denied
    case noBase = "no_base"
    /// The comparison or the list is no longer what it was: read the list again.
    case stale
    /// The file has no change now, or not the one of its row: read the list again.
    case gone
    case tooLarge = "too_large"
    case busy
    case timedOut = "timed_out"
    case failed
    case badRequest = "bad_request"
}
