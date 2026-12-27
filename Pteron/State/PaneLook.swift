import Foundation
import RexKit

/// What a pane is and shows now, read from the server in one go: what a reply is checked against,
/// before it is typed and again before its Return (`GlanceActions.reply`). A part the server
/// didn't tell is nil, and then nothing is typed.
struct PaneLook: Equatable, Sendable {
    var statuses: [String: ProgramStatus]
    var front: Program?
    /// The program in front takes a paste as one block (bracketed paste, mode 2004).
    var takesPaste: Bool?
    /// The screen's rows down to the cursor, the last one cut before it (`GhosttyInputRows`).
    var input: [String]?

    /// The program in front, read for this look. `FrontProgram` is what the app last heard of it,
    /// which a launch in the background never has.
    struct Program: Equatable, Sendable {
        var pid: Int
        /// Every name the server gives it.
        var names: Set<String>
        /// The agent it is. Nil for a shell, `ssh`, an editor and any other program.
        var agent: AgentKind?

        /// Nil when the server names nothing in front (`terminal.process`).
        init?(_ reply: JSONObject) {
            guard let o = reply.obj("foreground"), let pid = o.int("pid") else { return nil }
            self.pid = pid
            let label = ProcessNames.label(o)
            let paths = [o.str("name"), o.str("path"), o.str("invoked_path"), o.str("argv0"), o.str("script")]
            names = Set((paths.compactMap(\.self).map { ($0 as NSString).lastPathComponent } + [label]).filter { !$0.isEmpty })
            agent = AgentKind.fromProgram(label)
        }

        /// It is the agent that reported `status`: the very process that was in front then, by id
        /// and name, and the agent the report names. One that this agent started is another, also
        /// when it is of the same kind. An agent's launcher needs no rule of its own: it was in
        /// front at the report, so it is what has to be in front now.
        func reported(_ status: ProgramStatus) -> Bool {
            guard let agent, let owner = status.owner, owner.pid == pid, names.contains(owner.name) else { return false }
            return status.app.map { AgentKind.fromApp($0) == agent } ?? true
        }
    }
}

/// The text of a reply. Pure.
enum ReplyText {
    /// The longest reply that is typed, in characters and in bytes. Agents show a longer paste as
    /// a mark in its place ("[Pasted text #1]"), which doesn't say whose it is, so its Return
    /// would always be held back.
    static let limit = 700, bytes = 16 * 1024

    /// One line without control characters, so nothing in it can act as a key or end the paste.
    static func clean(_ text: String) -> String {
        let oneLine = text.components(separatedBy: .newlines.union(CharacterSet(charactersIn: "\t"))).filter { !$0.isEmpty }.joined(separator: " ")
        return String(String.UnicodeScalarView(oneLine.unicodeScalars.filter { $0.properties.generalCategory != .control }))
            .trimmingCharacters(in: .whitespaces)
    }

    static func fits(_ text: String) -> Bool { text.count <= limit && text.utf8.count <= bytes }
}

/// Whether what was pasted is what the agent's input shows, and all of it. An open menu ignores a
/// paste, and Return would pick a row. Pure.
enum EchoCheck {
    /// The rows down to the cursor (`PaneLook.input`) must end with a row that held `before`'s
    /// last one, what stood before the cursor when nothing was typed yet, and right behind it all
    /// of `text`, up to the cursor. So the same words elsewhere on the screen, a mark in place of
    /// the text, and anything typed before or after it are no echo.
    static func shows(_ text: String, before: [String], after: [String]) -> Bool {
        let typed = plain(text), all = plain(before.last ?? "") + typed
        guard !typed.isEmpty else { return false }
        var found = ""
        // The input box may have wrapped it.
        for row in after.reversed() {
            found = plain(row) + found
            if found == all { return true }
            if found.utf8.count > all.utf8.count { return false }
        }
        return false
    }

    /// Without what an input box adds when it wraps a line: spaces, line ends and its frame.
    private static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            !$0.properties.isWhitespace && !(0x2500...0x259F).contains($0.value)
        }))
    }
}
