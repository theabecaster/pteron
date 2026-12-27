import Foundation

/// One line of a file's diff, as the app shows it.
public struct DiffLine: Equatable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// The `@@` line a group of changes starts with. `text` is the whole line.
        case hunk
        case context
        case added
        case removed
        /// Git's note that the line above ends its file without a newline.
        case noNewline
    }

    /// Lines longer than this (UTF-16 units) are shown cut.
    public static let longest = 2000

    public var kind: Kind
    /// The line's number in the old file: context and removed lines.
    public var old: Int?
    /// The line's number in the new file: context and added lines.
    public var new: Int?
    /// The line without its mark and its line ending.
    public var text: String
    /// The line ends in CR LF. Kept apart, so a change of line endings alone can be told.
    public var hasReturn: Bool
    /// The line ends its file without a newline; a `noNewline` row says so below it.
    public var endsWithoutNewline: Bool
    /// Only printable ASCII and tabs, so every character is one column wide.
    public var isPlain: Bool
    /// The line can't be told exactly: bytes in it that are no text became U+FFFD, or the computer
    /// cut the patch inside its hunk.
    public var isInexact: Bool
    /// Longer than the app shows.
    public var isCut: Bool

    public init(kind: Kind, old: Int? = nil, new: Int? = nil, text: String, hasReturn: Bool = false,
                endsWithoutNewline: Bool = false, isInexact: Bool = false) {
        self.kind = kind
        self.old = old
        self.new = new
        self.text = text
        self.hasReturn = hasReturn
        self.endsWithoutNewline = endsWithoutNewline
        isPlain = text.utf8.allSatisfy { $0 == 0x09 || (0x20...0x7e).contains($0) }
        self.isInexact = isInexact
        isCut = text.utf16.count > Self.longest
    }

    /// Whether a comment may be made on the line: only on code the user saw whole and as it is.
    public var canComment: Bool {
        switch kind {
        case .hunk, .noNewline: false
        case .context, .added, .removed: !isInexact && !isCut
        }
    }

    /// The number the gutter and a comment give the line: the new file's, or a removed line's old one.
    public var number: Int? { new ?? old }

    /// The same line of code, wherever it stands now. An inexact line is never known to be the same.
    func isSame(as other: DiffLine) -> Bool {
        kind == other.kind && hasReturn == other.hasReturn && endsWithoutNewline == other.endsWithoutNewline && !isInexact && !other.isInexact
            && text.utf8.count == other.text.utf8.count && text.utf8.elementsEqual(other.text.utf8)  // `==` also takes two spellings of é for one
    }
}

/// A file's diff, read into lines.
public struct ParsedDiff: Equatable, Sendable {
    public let lines: [DiffLine]
    /// False when the computer cut the patch: there is more than `lines` shows.
    public var isComplete: Bool
    /// The stretches of lines one selection may take, in order. Known ahead: a drag asks for every
    /// frame, and must not walk through thousands of lines each time.
    private let runs: [ClosedRange<Int>]

    public init(lines: [DiffLine], isComplete: Bool = true) {
        self.lines = lines
        self.isComplete = isComplete
        var runs: [ClosedRange<Int>] = [], first: Int?, last = 0
        for (row, line) in lines.enumerated() {
            if line.canComment {
                first = first ?? row
                last = row
            } else if line.kind != .noNewline, let start = first {
                runs.append(start...last)
                first = nil
            }
        }
        if let first { runs.append(first...last) }
        self.runs = runs
    }

    /// The rows a selection takes that starts at row `anchor` and is dragged to `target`: up to the
    /// first row that can't take a comment, so it stays inside one hunk. Nil when it can't start there.
    public func rows(from anchor: Int, to target: Int) -> ClosedRange<Int>? {
        guard lines.indices.contains(anchor), lines[anchor].canComment else { return nil }
        var low = 0, high = runs.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if runs[mid].lowerBound <= anchor { low = mid } else { high = mid - 1 }
        }
        var end = min(max(target, runs[low].lowerBound), runs[low].upperBound)
        while !lines[end].canComment { end += end < anchor ? 1 : -1 }  // Off the note between two lines.
        return min(anchor, end)...max(anchor, end)
    }

    /// Where a line of an earlier version is now: the same line nearest to where it was. Nil when
    /// it is gone. Good for keeping a place on screen, not for a comment (`ReviewComment`).
    public func row(like line: DiffLine, near row: Int) -> Int? {
        lines.indices.lazy.filter { lines[$0].isSame(as: line) }.min { abs($0 - row) < abs($1 - row) }
    }
}

/// Reads the patch text of one file, from its first `@@` on. It goes by the counts in the `@@`
/// lines, so a source line that starts with `---` or `@@` is never taken for a header.
public enum DiffParser {
    /// Nil when the text is no patch or its counts don't add up: a diff is never guessed.
    /// - Parameters:
    ///   - truncated: the computer cut the patch after a line, so its last hunk may be short.
    ///   - inexact: bytes that are no text became U+FFFD. Without it, a U+FFFD is the file's own.
    public static func parse(_ patch: String, truncated: Bool = false, inexact: Bool = false) -> ParsedDiff? {
        let bytes = Array(patch.utf8)
        var lines: [DiffLine] = []
        var old = 0, new = 0, oldLeft = 0, newLeft = 0
        var at = 0, hunk = 0
        // A file that became a link has two patches, one that removes it and one that adds the link.
        var inHeader = false
        while at < bytes.count {
            let end = bytes[at...].firstIndex(of: 0x0a) ?? bytes.count
            let raw = bytes[at..<end]
            at = end + 1

            if raw.first == 0x5c, !inHeader {  // "\ No newline at end of file"
                guard let above = lines.last, above.kind != .hunk, above.kind != .noNewline else { return nil }
                // Without a newline there is no CR LF: the CR is the file's last character.
                lines[lines.count - 1] = DiffLine(kind: above.kind, old: above.old, new: above.new,
                                                  text: above.hasReturn ? above.text + "\r" : above.text,
                                                  endsWithoutNewline: true, isInexact: above.isInexact)
                lines.append(DiffLine(kind: .noNewline, text: "No newline at end of file"))
                continue
            }
            if oldLeft == 0, newLeft == 0 {
                guard let h = header(raw) else {
                    if raw.starts(with: Array("diff --git ".utf8)) { inHeader = true }
                    if inHeader { continue }
                    return nil
                }
                inHeader = false
                (old, oldLeft, new, newLeft) = h
                hunk = lines.count
                lines.append(DiffLine(kind: .hunk, text: String(decoding: raw, as: UTF8.self)))
                continue
            }
            let kind: DiffLine.Kind
            switch raw.first {
            case 0x20, nil: kind = .context
            case 0x2b: kind = .added
            case 0x2d: kind = .removed
            default: return nil
            }
            let takesOld = kind != .added, takesNew = kind != .removed
            guard !takesOld || oldLeft > 0, !takesNew || newLeft > 0 else { return nil }
            var body = raw.dropFirst()
            let hasReturn = body.last == 0x0d
            if hasReturn { body.removeLast() }
            let text = String(decoding: body, as: UTF8.self)
            lines.append(DiffLine(kind: kind, old: takesOld ? old : nil, new: takesNew ? new : nil,
                                  text: text, hasReturn: hasReturn,
                                  isInexact: inexact && text.unicodeScalars.contains("\u{FFFD}")))
            if takesOld { old += 1; oldLeft -= 1 }
            if takesNew { new += 1; newLeft -= 1 }
        }
        if oldLeft > 0 || newLeft > 0 {
            guard truncated else { return nil }
            for i in hunk..<lines.count { lines[i].isInexact = true }
        }
        return ParsedDiff(lines: lines, isComplete: !truncated)
    }

    /// `@@ -12,3 +14,4 @@ func load()`: where each side starts and how many lines it has.
    private static func header(_ raw: ArraySlice<UInt8>) -> (Int, Int, Int, Int)? {
        var rest = raw
        func take(_ text: StaticString) -> Bool {
            let want = UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount)
            guard rest.starts(with: want) else { return false }
            rest = rest.dropFirst(want.count)
            return true
        }
        func number() -> Int? {
            let digits = rest.prefix { (0x30...0x39).contains($0) }
            guard (1...9).contains(digits.count) else { return nil }
            rest = rest.dropFirst(digits.count)
            return digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        }
        func side() -> (Int, Int)? {
            guard let start = number() else { return nil }
            guard take(",") else { return (start, 1) }
            return number().map { (start, $0) }
        }
        guard take("@@ -"), let a = side(), take(" +"), let b = side(), take(" @@"), a.1 + b.1 > 0 else { return nil }
        return (a.0, a.1, b.0, b.1)
    }
}
