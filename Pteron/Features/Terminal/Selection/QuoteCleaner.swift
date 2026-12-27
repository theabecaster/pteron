import Foundation

/// Makes selected terminal text readable as a quote (docs/selection.md, Reply): the agent's own
/// drawing goes (its mark before a message, the frame around it, the indent under it), and what
/// it wrote stays. Every rule is narrow: where text could be code, a list or a table, it stays.
enum QuoteCleaner {
    /// Marks an agent draws at the left edge before a message, taken off the first line only:
    /// further down `•` is a list item. Claude Code: `❯` the person's. Codex: `›` the person's,
    /// `•` its own. `>`: older versions'.
    private static let firstLineMarks: Set<Character> = ["❯", "›", "•", ">"]
    /// Marks no text starts a line with, taken off any line. Claude Code: `⏺` (`●` where the font
    /// has no `⏺`) its own message, `⎿` the line under one.
    private static let marks: Set<Character> = ["⏺", "●", "⎿"]
    private static let borders: Set<Character> = ["│", "┃", "║", "▌", "▎", "▏"]
    private static let columnLines: Set<Character> = ["│", "┃", "║"]
    private static let junctions: Set<Character> = ["├", "┤", "┬", "┴", "┼", "╞", "╡", "╤", "╧", "╪", "╠", "╣", "╦", "╩", "╬"]

    /// Nil when nothing is left. `startColumn` is the column the selection starts at; nil where
    /// that isn't known.
    static func clean(_ raw: String, startColumn: Int?) -> String? {
        var lines = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in trimmedEnd(line.filter { c in !c.unicodeScalars.contains { $0.properties.generalCategory == .control } }) }
        let wholeFirst = startColumn == 0
        var at = 0
        while at < lines.count {
            guard !lines[at].isEmpty else { at += 1; continue }
            let end = lines[at...].firstIndex(of: "") ?? lines.count
            clearDrawing(&lines[at..<end], wholeFirst: at > 0 || wholeFirst)
            at = end
        }
        clearMarks(&lines, wholeFirst: wholeFirst)
        clearIndent(&lines, startColumn: startColumn)
        var out: [String] = []
        for line in lines.map({ trimmedEnd($0) }) where !(line.isEmpty && out.last?.isEmpty != false) { out.append(line) }
        if out.last?.isEmpty == true { out.removeLast() }
        return out.isEmpty ? nil : out.joined(separator: "\n")
    }

    /// Frames and rules in one block of lines without an empty one. A table or a tree keeps all
    /// of its lines.
    private static func clearDrawing(_ block: inout ArraySlice<String>, wholeFirst: Bool) {
        guard !block.contains(where: hasColumns) else { return }
        for i in block.indices where isRule(block[i]) { block[i] = "" }
        // The line a selection starts in the middle of has no left edge to count.
        let left = block.indices.filter { !block[$0].isEmpty && (wholeFirst || $0 > block.startIndex) }
        if let edge = common(left.map { block[$0].first { $0 != " " } }) {
            for i in left where block[i].first(where: { $0 != " " }) == edge {
                // A space in its place keeps the columns, for the indent.
                block[i] = trimmedEnd(block[i].replacing(edge.description, with: " ", maxReplacements: 1))
            }
        }
        let right = block.indices.filter { !block[$0].isEmpty }
        if let edge = common(right.map { block[$0].last }) {
            for i in right where block[i].last == edge { block[i] = trimmedEnd(String(block[i].dropLast())) }
        }
    }

    /// The border most of these lines have at one edge: at least two of them and 80%.
    private static func common(_ edges: [Character?]) -> Character? {
        borders.first { b in
            let n = edges.count { $0 == b }
            return n >= 2 && n * 5 >= edges.count * 4
        }
    }

    /// Only lines and blocks (U+2500 to U+259F) and spaces.
    private static func isRule(_ line: String) -> Bool {
        line.unicodeScalars.allSatisfy { $0 == " " || (0x2500...0x259F).contains($0.value) }
    }

    /// Lines between columns, as in a table, or the branches of a tree. A frame's own edges and
    /// the ends of a rule across it are neither.
    private static func hasColumns(_ line: String) -> Bool {
        let body = line.drop { $0 == " " }
        if !isRule(line), let first = body.first, junctions.contains(first) || first == "└" { return true }
        return body.dropFirst().dropLast().contains { columnLines.contains($0) || junctions.contains($0) }
    }

    private static func clearMarks(_ lines: inout [String], wholeFirst: Bool) {
        // At the screen's left edge and nowhere else: one of several is a list's, or a quote's.
        if wholeFirst, let first = lines.first, let c = first.first, firstLineMarks.contains(c), isMark(first[...]),
           !lines.dropFirst().contains(where: { $0.first == c }) {
            lines[0] = "  " + first.dropFirst(2)
        }
        for i in lines.indices {
            let indent = lines[i].prefix { $0 == " " }, rest = lines[i][indent.endIndex...]
            guard let c = rest.first, marks.contains(c), isMark(rest) else { continue }
            lines[i] = indent + "  " + rest.dropFirst(2)
        }
    }

    /// The character, then a space (a no-break one in Claude Code's input) or nothing.
    private static func isMark(_ line: Substring) -> Bool {
        line.count == 1 || line.dropFirst().first == " " || line.dropFirst().first == "\u{A0}"
    }

    /// The indent all lines share goes. A selection that starts inside a line leaves out
    /// `startColumn` columns of it, so only what the shared indent takes beyond those goes there;
    /// where that isn't known, no more goes than agents put under a message.
    private static func clearIndent(_ lines: inout [String], startColumn: Int?) {
        func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }
        let rest = lines.indices.dropFirst().filter { !lines[$0].isEmpty }
        let own = lines.first.map { $0.isEmpty ? Int.max : indent($0) + (startColumn ?? 0) } ?? .max
        let shared = min(rest.map { indent(lines[$0]) }.min() ?? .max, startColumn == nil ? 2 : own)
        if let startColumn, shared < .max { lines[0] = String(lines[0].dropFirst(max(0, shared - startColumn))) }
        else if !lines.isEmpty { lines[0] = String(lines[0].drop { $0 == " " }) }
        guard shared < .max else { return }
        for i in rest { lines[i] = String(lines[i].dropFirst(shared)) }
    }

    private static func trimmedEnd(_ line: String) -> String {
        guard let last = line.lastIndex(where: { $0 != " " && $0 != "\u{A0}" }) else { return "" }
        return String(line[...last])
    }
}
