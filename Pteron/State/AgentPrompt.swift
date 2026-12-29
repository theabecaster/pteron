import Foundation
import RexKit

/// A pane's screen as text, and where its cursor stands (`GhosttyInputRows`).
struct ScreenRows: Equatable, Sendable {
    /// Every row, from the top.
    var rows: [String]
    /// The cursor's row, and what stands in it before the cursor and from the cursor on.
    var row: Int
    var before: String
    var after: String
    /// What stands from the cursor on is drawn faint, so nobody typed it: an agent's hint in an
    /// empty field. The cell under the cursor doesn't count, as agents draw their own cursor there.
    var hint = false
}

/// The field an agent takes its messages in, found on its screen with the cursor in it. Nil for
/// everything else that takes typing or Return: a list, a filter, the search in earlier messages, a
/// question, another agent, a layout this app doesn't know. Pure.
///
/// Known are Claude Code's (2.1) and Codex's (0.177); `AgentPromptTests` holds their screens.
struct AgentPrompt: Equatable, Sendable {
    /// What stands in the field before the cursor.
    private var typed: String
    /// What stands behind it: nothing, a hint the agent shows in an empty field, or text.
    private var rest: String
    /// Nothing is typed in it, and it is surely the agent's main one.
    private(set) var isEmpty = false

    init?(_ screen: ScreenRows, of agent: AgentKind) {
        guard screen.rows.indices.contains(screen.row) else { return nil }
        let found: (first: Int, last: Int)? = switch agent {
        case .claude: Self.claude(screen)
        case .codex: Self.codex(screen)
        default: nil
        }
        // The cursor stands behind the field's mark.
        guard let found, screen.row > found.first || !screen.before.isEmpty else { return nil }
        let above = screen.rows[found.first..<screen.row] + [screen.before]
        typed = above.joined(separator: "\n").dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
        rest = ([screen.after] + screen.rows[screen.row...found.last].dropFirst()).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // In a further row there is at least a line end before the cursor.
        guard typed.isEmpty, screen.row == found.first, rest.isEmpty || screen.hint else { return }
        // The same field takes text for a side conversation, a teammate or a new session, and only
        // its hint tells. Where a narrow pane cuts the hint too short to tell, it is none.
        switch agent {
        case .codex: guard rest.hasPrefix("Ask Codex") else { return nil }
        // Its main field has no hint, or a suggestion, which may be any text.
        default: guard rest.isEmpty || !Self.others.contains(where: { rest.hasPrefix($0) || $0.hasPrefix(rest) }) else { return nil }
        }
        isEmpty = true
    }

    private static let others = ["describe a task for a new session", "Message @"]

    /// `❯` and the text, between two rules across the pane. Below are the person's own status lines,
    /// or the search in earlier messages.
    private static func claude(_ screen: ScreenRows) -> (first: Int, last: Int)? {
        // One of them may carry a name.
        func isRule(_ row: String) -> Bool { row.hasPrefix("──") && row.hasSuffix("─") }
        guard let top = screen.rows[..<screen.row].lastIndex(where: isRule),
              let bottom = screen.rows[screen.row...].firstIndex(where: isRule), bottom > screen.row,
              begins(screen.rows[top + 1], with: "❯"),
              !screen.rows[bottom...].contains(where: { $0.contains("search prompts:") || $0.contains("no matching prompt:") })
        else { return nil }
        return (top + 1, bottom - 1)
    }

    /// `›` and the text, down to an empty row. Below that is a status line, where the fields of its
    /// dialogs, which look the same, tell what enter does.
    private static func codex(_ screen: ScreenRows) -> (first: Int, last: Int)? {
        let rows = screen.rows
        // The cursor may stand in a new row that is still empty.
        guard let first = rows[...screen.row].lastIndex(where: { begins($0, with: "›") }),
              rows[first..<screen.row].dropFirst().allSatisfy(isIndented),
              first == screen.row || isBlank(rows[screen.row]) || isIndented(rows[screen.row]) else { return nil }
        let last = (rows[screen.row...].dropFirst().firstIndex(where: isBlank) ?? rows.count) - 1
        guard !rows[(last + 1)...].contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("enter ") }) else { return nil }
        return (first, last)
    }

    private static func begins(_ row: String, with mark: Character) -> Bool {
        row.first == mark && row.dropFirst().first?.isWhitespace != false
    }
    private static func isBlank(_ row: String) -> Bool { row.allSatisfy(\.isWhitespace) }
    private static func isIndented(_ row: String) -> Bool { !isBlank(row) && row.hasPrefix("  ") }

    /// The field holds `text`, all of it and nothing else, and the cursor stands at its end. So an
    /// agent's mark for a long paste, or anything typed meanwhile, doesn't count.
    func holds(_ text: String) -> Bool {
        let pasted = Self.plain(text)
        return !pasted.isEmpty && rest.isEmpty && Self.plain(typed) == pasted
    }

    /// Text left half typed in the agent's main field, which a reply may clear.
    struct HalfTyped: Equatable, Sendable {
        /// Its rows as drawn, without the field's mark.
        var text: String
        /// Enough of Ctrl-U to empty the field: one press for what a row holds and one for its line
        /// end. In an empty field a press does nothing.
        var keys: String

        /// `later` is all of this text or a beginning of it, wrapped anew or not, so nothing shows that
        /// anybody typed. Where all of it is there, a space or a line end more was typed.
        func shrinks(to later: HalfTyped) -> Bool {
            let old = AgentPrompt.plain(text), new = AgentPrompt.plain(later.text)
            return old == new ? later.text.count <= text.count : old.hasPrefix(new)
        }
    }

    /// The most rows that are cleared. Claude Code ignores 64 presses in one write, as if they were
    /// a paste, and takes 48.
    static let clearableRows = 16

    /// The text in the agent's field, where that is surely its main one, with all of the text on
    /// the screen and the cursor at its end. Nil for all else. The hint that tells the main field
    /// from a side conversation, another agent or a new session is gone once something is typed, so
    /// here the rows around the field must tell, and what isn't known there counts as another one.
    static func halfTyped(_ screen: ScreenRows, of agent: AgentKind) -> HalfTyped? {
        guard screen.rows.indices.contains(screen.row), isBlank(screen.after),
              let first = mainRow(screen, of: agent), screen.row - first < clearableRows else { return nil }
        // The cursor may stand in a row that is trimmed shorter than where it is.
        let text = (screen.rows[first..<screen.row] + [screen.before]).joined(separator: "\n").dropFirst()
        // In a further row there is at least a line end.
        guard screen.row > first || !text.allSatisfy(\.isWhitespace) else { return nil }
        return HalfTyped(text: String(text), keys: String(repeating: "\u{15}", count: 2 * (screen.row - first + 1)))
    }

    /// How the first row begins that `mainField` looks at: the rule above Claude Code's field, Codex's
    /// field itself.
    static func topMark(of agent: AgentKind) -> UInt32? {
        switch agent {
        case .claude: 0x2500  // ─
        case .codex: 0x203A  // ›
        default: nil
        }
    }

    /// The agent's main field with the cursor at the end of its text, for predicted echo. Nil for any
    /// field that isn't surely the main one, as in `halfTyped`. Read under the terminal's lock while the
    /// person types, so nothing here or below it uses a regular expression: each costs some 100 µs.
    static func mainField(_ screen: ScreenRows, of agent: AgentKind) -> EchoField? {
        let prompt = AgentPrompt(screen, of: agent), isEmpty = prompt?.isEmpty ?? false
        guard screen.rows.indices.contains(screen.row), isEmpty || isBlank(screen.after),
              let first = mainRow(screen, of: agent, anyTime: true) else { return nil }
        let inserts = screen.rows[screen.row...].contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("-- INSERT -- ") }
        if isEmpty { return EchoField(markRow: first, hinted: prompt?.rest.isEmpty == false, inserts: inserts) }
        let text = (screen.rows[first..<screen.row] + [screen.before]).joined(separator: "\n").dropFirst()
        return text.first { !$0.isWhitespace }.flatMap { $0.unicodeScalars.first }.map { EchoField(markRow: first, first: $0.value, inserts: inserts) }
    }

    /// The first row of the field that is surely the agent's main one. `anyTime`: also an empty one, and
    /// while the agent works.
    private static func mainRow(_ screen: ScreenRows, of agent: AgentKind, anyTime: Bool = false) -> Int? {
        switch agent {
        case .claude: claudeMain(screen)
        case .codex: codexMain(screen, anyTime: anyTime)
        default: nil
        }
    }

    /// The first row of Claude Code's main field. The rule above it carries a name for a subagent's
    /// field, and also for a session the person named: then the list below must show "main" as the
    /// one on screen. The field for a new session has no mode that is "on" below it.
    private static func claudeMain(_ screen: ScreenRows) -> Int? {
        guard let field = claude(screen), field.last == screen.row else { return nil }
        let below = screen.rows[(field.last + 2)...].map { $0.trimmingCharacters(in: .whitespaces) }
        guard screen.rows[field.first - 1].trimmingCharacters(in: .whitespaces).allSatisfy({ $0 == "─" })
                || below.contains(where: { $0.hasPrefix("⏺ main") }),
              below.contains(where: namesMode),
              !below.contains(where: { $0.hasPrefix("◯ main") || $0.contains("esc to stop") || $0.contains("· enter to ") })
        else { return nil }
        return field.first
    }

    /// "⏵⏵ auto mode on" and what may follow it, behind vim's "-- INSERT -- " or not. Every space counts:
    /// `mainField` looks for the same prefix.
    private static func namesMode(_ row: String) -> Bool {
        var rest = row[...]
        if rest.hasPrefix("-- INSERT -- ") { rest = rest.dropFirst(13) }
        guard let mark = ["⏵⏵ ", "⏸ "].first(where: rest.hasPrefix) else { return false }
        rest = rest.dropFirst(mark.count)
        let name = rest.prefix { $0 == " " || $0.isASCII && $0.isLowercase }
        return (name.dropFirst() + (name.endIndex == rest.endIndex ? " " : "")).contains(" on ")
    }

    /// The first row of Codex's main field. Below it stand an empty row, the status line and, as the
    /// screen's last row, the hints, where a side conversation says so if it has the room. Where it
    /// has not, the status line still ends with the name of the agent on screen. The hints name
    /// keys while the field is empty or Codex works.
    private static func codexMain(_ screen: ScreenRows, anyTime: Bool) -> Int? {
        let rows = screen.rows, row = screen.row
        guard let first = rows[...row].lastIndex(where: { begins($0, with: "›") }),
              rows[first...row].dropFirst().allSatisfy({ isBlank($0) || isIndented($0) }),
              // An arrow at the edge says that there is more text above. Where a side conversation has
              // a column of its own, the line between the two stands in every row, so none is blank.
              !rows[first].hasSuffix("↑"), row + 3 < rows.count, isBlank(rows[row + 1]) else { return nil }
        let status = rows[(row + 2)..<(rows.count - 1)].map { $0.trimmingCharacters(in: .whitespaces) }
        var hints = rows[rows.count - 1].trimmingCharacters(in: .whitespaces)[...]
        if anyTime {
            for known in [["← for agents", "tab to queue message"], [" · "], ["? for shortcuts", "esc to interrupt"]] {
                if let hint = known.first(where: hints.hasPrefix) { hints = hints.dropFirst(hint.count) }
            }
        }
        guard status.allSatisfy({ !$0.isEmpty && !$0.contains("enter ") && !$0.contains("esc ") }),
              isQuiet(hints) else { return nil }
        let line = status.joined(separator: " "), name = line.components(separatedBy: " · ").last ?? ""
        guard !line.hasSuffix("…"), !name.hasPrefix("Agent"), !name.hasPrefix("`"), !name.hasSuffix("]") || name == "Main [default]" else { return nil }
        return first
    }

    /// Codex's hints say no more than the key for a side conversation and a count of warnings, each or both:
    /// "ctrl+s for side", "⚠ 2 warnings · /status to view".
    private static func isQuiet(_ hints: Substring) -> Bool {
        func afterWord(_ text: Substring) -> Substring { text.drop { !$0.isWhitespace } }
        var rest = hints
        let key = afterWord(rest)
        if key.startIndex > rest.startIndex, key.hasPrefix(" for side") { rest = key.dropFirst(9) }
        rest = rest.drop(while: \.isWhitespace)
        if rest.isEmpty { return true }
        guard rest.hasPrefix("⚠ ") else { return false }
        let count = rest.dropFirst(2)
        rest = count.drop { $0.unicodeScalars.first?.properties.numericType != nil }
        guard rest.startIndex > count.startIndex else { return false }
        if let word = [" warnings", " warning"].first(where: rest.hasPrefix) { rest = rest.dropFirst(word.count) }
        if rest.isEmpty { return true }
        guard rest.hasPrefix(" · ") else { return false }
        let view = rest.dropFirst(3), end = afterWord(view)
        return end.startIndex > view.startIndex && (end.isEmpty || end == " to view")
    }

    /// Without the spaces and line ends a field adds or drops when it wraps.
    private static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isWhitespace }))
    }
}
