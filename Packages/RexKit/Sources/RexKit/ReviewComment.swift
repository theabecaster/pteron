import Foundation

/// A comment on lines of a file's diff. It keeps the lines it was made on, so it always says what
/// it is about, whatever happens to the file after.
public struct ReviewComment: Identifiable, Equatable, Sendable {
    /// How the comment stands to the file as it was last read. `now` is that version's stamp, or
    /// nil when the file had no changes left.
    public enum State: Equatable, Sendable {
        /// Its lines are in the diff, exactly and only once.
        case current
        /// They are not. It stays out of the message until the user keeps it.
        case changed(now: String?)
        /// The user saw that they changed and kept the comment, for that version of the file.
        case kept(now: String?)
    }

    /// How many lines on each side of the commented ones must match too.
    static let surrounding = 3

    public let id: UUID
    public let path: String
    /// The version of the file's diff the lines below were read from (`FileDiff.stamp`).
    public private(set) var stamp: String
    /// The commented lines, with their numbers in that version.
    public private(set) var lines: [DiffLine]
    private var before: [DiffLine]
    private var after: [DiffLine]
    public private(set) var state = State.current
    public var text: String

    /// Nil when `rows` holds a line that can't take a comment, or crosses into another hunk.
    public init?(id: UUID = UUID(), path: String, stamp: String, diff: ParsedDiff, rows: ClosedRange<Int>, text: String) {
        guard diff.rows(from: rows.lowerBound, to: rows.upperBound) == rows else { return nil }
        self.id = id
        self.path = path
        self.stamp = stamp
        self.text = text
        lines = []
        before = []
        after = []
        take(rows, of: diff)
    }

    private mutating func take(_ rows: ClosedRange<Int>, of diff: ParsedDiff) {
        let all = diff.lines
        lines = Array(all[rows])
        before = all[..<rows.lowerBound].suffix(Self.surrounding).reversed().prefix { $0.kind != .hunk }.reversed()
        after = Array(all[(rows.upperBound + 1)...].prefix(Self.surrounding).prefix { $0.kind != .hunk })
    }

    /// Whether the message to the agent has it.
    public var isSent: Bool {
        if case .changed = state { false } else { true }
    }

    /// The user saw "These lines changed" and wants the comment sent as it is.
    public mutating func keep() {
        if case .changed(let now) = state { state = .kept(now: now) }
    }

    /// The comment after its file was read again. It moves with its lines only when they and the
    /// lines around them are there once, unchanged; anything less marks it changed.
    /// - Parameter diff: nil when the file has no changes now, or none that can be shown.
    public func refreshed(diff: ParsedDiff?, stamp now: String?) -> ReviewComment {
        var c = self
        if now == stamp {
            c.state = .current
        } else if let diff, let now, let rows = find(in: diff) {
            c.take(rows, of: diff)
            c.stamp = now
            c.state = .current
        } else if state != .kept(now: now) {
            c.state = .changed(now: now)
        }
        return c
    }

    /// The one place the lines and those around them are in `diff`. A cut diff proves nothing: the
    /// part that is missing may hold them a second time.
    private func find(in diff: ParsedDiff) -> ClosedRange<Int>? {
        guard diff.isComplete else { return nil }
        let wanted = before + lines + after
        guard wanted.count <= diff.lines.count else { return nil }
        var found: Int?
        for start in 0...(diff.lines.count - wanted.count)
        where zip(wanted, diff.lines[start...]).allSatisfy({ $0.isSame(as: $1) }) {
            guard found == nil else { return nil }
            found = start
        }
        guard let found else { return nil }
        let first = found + before.count
        return first...(first + lines.count - 1)
    }

    /// The rows it shows under, in the diff with its `stamp`. Nil while its lines are changed.
    public func rows(in diff: ParsedDiff) -> ClosedRange<Int>? {
        guard state == .current, let first = diff.lines.firstIndex(of: lines[0]),
              diff.lines[first...].starts(with: lines) else { return nil }
        return first...(first + lines.count - 1)
    }
}

/// The text that hands comments to an agent.
public enum ReviewMessage {
    static let quotedLines = 6
    static let quotedCharacters = 200

    /// Nil when no comment may be sent.
    /// - Parameter folder: the repository, as the user knows it (`~/app`).
    public static func text(folder: String, comments: [ReviewComment]) -> String? {
        let sent = comments.filter(\.isSent)
        guard !sent.isEmpty else { return nil }
        let items = sent.enumerated().map { "\($0 + 1). \(item($1))" }
        return (["Comments on the changes in \(VisibleText.clean(folder)):"] + items).joined(separator: "\n\n")
    }

    private static func item(_ c: ReviewComment) -> String {
        let code = c.lines.filter { $0.kind != .noNewline }
        let kinds = Set(code.map(\.kind))
        // A range with lines of more than one kind says of each quoted line which it is.
        let mixed = kinds.count > 1
        var head = VisibleText.clean(c.path)
        // New numbers when there are any: a removed line's own number means nothing among them.
        let new = code.compactMap(\.new)
        let numbers = new.isEmpty ? code.compactMap(\.old) : new
        if let first = numbers.first, let last = numbers.last {
            head += first == last ? ":\(first)" : ":\(first)-\(last)"
        }
        if mixed {
            head += " (diff)"
        } else if kinds == [.added] {
            head += " (+)"
        } else if kinds == [.removed] {
            head += " (-)"
        }
        if case .kept = c.state { head += ", changed since" }
        var out = [head]
        for line in code.prefix(quotedLines) {
            let mark = !mixed ? "" : line.kind == .added ? "+" : line.kind == .removed ? "-" : " "
            let cut = line.text.count > quotedCharacters
            out.append("> \(mark)\(VisibleText.clean(String(line.text.prefix(quotedCharacters))))\(cut ? "…" : "")")
        }
        if code.count > quotedLines {
            let more = code.count - quotedLines
            out.append("> … \(more) more \(more == 1 ? "line" : "lines")")
        }
        out.append(VisibleText.clean(c.text, keepsNewlines: true))
        return out.joined(separator: "\n")
    }
}

/// Text from a file, with the characters nobody would see made visible.
public enum VisibleText {
    /// Control characters, direction marks, invisible characters and line separators become U+FFFD:
    /// they could hide text, or make a line read otherwise than the computer reads it. Tabs stay,
    /// and so do the joiners emoji and some scripts are written with.
    public static func clean(_ text: String, keepsNewlines: Bool = false) -> String {
        func hides(_ s: Unicode.Scalar) -> Bool {
            switch s.value {
            case 0x09: false
            case 0x0a: !keepsNewlines
            case 0..<0x20, 0x7f..<0xa0, 0xad, 0x61c, 0x180e, 0x200b, 0x200e, 0x200f, 0x2028...0x202e, 0x2060...0x206f,
                 0xfeff, 0xfff9...0xfffb, 0xe0000...0xe007f: true
            default: false
            }
        }
        guard text.unicodeScalars.contains(where: hides) else { return text }
        var out = String.UnicodeScalarView()
        for s in text.unicodeScalars { out.append(hides(s) ? "\u{FFFD}" : s) }
        return String(out)
    }
}
