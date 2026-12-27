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

    /// Without the spaces and line ends a field adds or drops when it wraps.
    private static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isWhitespace }))
    }
}
