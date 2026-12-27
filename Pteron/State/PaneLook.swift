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
    /// The screen and its cursor, where the agent's own field is looked for (`AgentPrompt`).
    var screen: ScreenRows?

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
            // Claude Code's own installer names the program by its version, and Rex on Linux tells
            // nothing but that and its path: ".../claude/versions/2.1.329".
            agent = AgentKind.fromProgram(label) ?? o.str("path").flatMap(ProcessNames.versioned).flatMap(AgentKind.fromProgram)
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
