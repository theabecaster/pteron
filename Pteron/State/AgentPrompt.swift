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
}

/// The field an agent takes its messages in, found on its screen with the cursor in it. Nil for
/// everything else that takes typing or Return: a list, a filter, the search in earlier messages, a
/// question, another agent, a layout this app doesn't know. Pure.
///
/// Known are Claude Code's (2.1) and Codex's (0.177); `AgentPromptTests` holds their screens.
struct AgentPrompt: Equatable, Sendable {
    /// What stands in the field before the cursor.
    var typed: String
    /// What stands behind it: nothing, a hint the agent shows in an empty field, or text.
    var rest: String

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
        // The same field where its text goes to someone else than the agent that finished: a new
        // session, a teammate, a side conversation.
        if typed.isEmpty, Self.others.contains(where: { rest.hasPrefix($0) }) { return nil }
    }

    private static let others = ["describe a task for a new session", "Message @", "Ask a follow-up question"]

    /// `❯` and the text, between two rules across the pane. Below are the person's own status lines,
    /// or the search in earlier messages.
    private static func claude(_ screen: ScreenRows) -> (first: Int, last: Int)? {
        // One of them may carry a name.
        func isRule(_ row: String) -> Bool { row.hasPrefix("──") && row.hasSuffix("─") }
        guard let top = screen.rows[..<screen.row].lastIndex(where: isRule),
              let bottom = screen.rows[screen.row...].firstIndex(where: isRule), bottom > screen.row,
              begins(screen.rows[top + 1], with: "❯"),
              screen.rows[(top + 2)..<bottom].allSatisfy({ isBlank($0) || isIndented($0) }),
              !screen.rows[bottom...].contains(where: { $0.contains("search prompts:") || $0.contains("no matching prompt:") })
        else { return nil }
        return (top + 1, bottom - 1)
    }

    /// `›` and the text, with an empty row above and below. Below that is a status line, where the
    /// fields of its dialogs, which look the same, tell what enter does.
    private static func codex(_ screen: ScreenRows) -> (first: Int, last: Int)? {
        let rows = screen.rows
        var first = screen.row
        while !begins(rows[first], with: "›") {
            // The cursor may stand in a new row that is still empty.
            guard first > 0, isIndented(rows[first]) || (first == screen.row && isBlank(rows[first])) else { return nil }
            first -= 1
        }
        guard first == 0 || isBlank(rows[first - 1]),
              // A choice in a list: "› 1. Yes".
              rows[first].range(of: #"^›\s*\d+\. "#, options: .regularExpression) == nil else { return nil }
        var last = screen.row
        while last + 1 < rows.count, isIndented(rows[last + 1]) { last += 1 }
        guard last + 1 == rows.count || isBlank(rows[last + 1]) else { return nil }
        for row in rows[(last + 1)...] {
            let hint = row.trimmingCharacters(in: .whitespaces)
            if hint.hasPrefix("enter ") || hint.contains("reverse-i-search") || hint.contains("esc close") { return nil }
        }
        return (first, last)
    }

    private static func begins(_ row: String, with mark: Character) -> Bool {
        row.first == mark && row.dropFirst().first?.isWhitespace != false
    }
    private static func isBlank(_ row: String) -> Bool { row.allSatisfy(\.isWhitespace) }
    private static func isIndented(_ row: String) -> Bool { !isBlank(row) && row.prefix(2).count == 2 && row.prefix(2).allSatisfy(\.isWhitespace) }

    /// With `text` behind what stands there it is no plain message: a command of the agent's or the
    /// shell's, or its last word names a file or a skill. The agent then offers a list, and Return
    /// picks from it instead of sending.
    func isCommand(with text: String) -> Bool {
        let whole = typed + text
        guard !whole.hasPrefix("/"), !whole.hasPrefix("!") else { return true }
        guard let word = whole.split(whereSeparator: \.isWhitespace).last, let mark = word.first else { return false }
        // "$5" and "#12" are no names.
        return "/@".contains(mark) || ("$#".contains(mark) && word.dropFirst().first?.isNumber != true)
    }

    /// The field, `before` until then, took `text`, all of it and nothing else, and the cursor
    /// stands at its end. So an agent's mark for a long paste, or anything typed meanwhile before,
    /// in or behind it, doesn't count.
    func shows(_ text: String, after before: AgentPrompt) -> Bool {
        let pasted = Self.plain(text)
        return !pasted.isEmpty && rest.isEmpty && Self.plain(typed) == Self.plain(before.typed) + pasted
    }

    /// Without the spaces and line ends a field adds or drops when it wraps.
    private static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isWhitespace }))
    }
}
