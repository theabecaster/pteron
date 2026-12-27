import Foundation
import RexKit

/// What a pane is and shows now, read from the server in one go: what a reply is checked against,
/// before it is typed and again before its Return (`GlanceActions.reply`). A part the server
/// didn't tell is nil, and then nothing is typed.
struct PaneLook: Equatable, Sendable {
    var statuses: [String: ProgramStatus]
    var programs: Programs?
    /// The program in front takes a paste as one block (bracketed paste, mode 2004).
    var takesPaste: Bool?
    /// The newest text of the terminal.
    var text: String?

    /// The program in front and its parents, nearest first.
    struct Programs: Equatable, Sendable {
        struct Program: Equatable, Sendable {
            var pid: Int
            /// Every name the server gives it.
            var names: Set<String>
            var agent: Bool
        }

        var front: Program
        var parents: [Program]

        /// Nil when the server names nothing in front (`terminal.process`).
        init?(_ reply: JSONObject) {
            guard let front = reply.obj("foreground").flatMap(Self.program) else { return nil }
            self.front = front
            parents = reply.arr("ancestors").compactMap(Self.program)
        }

        private static func program(_ o: JSONObject) -> Program? {
            guard let pid = o.int("pid") else { return nil }
            let label = ProcessNames.label(o)
            let paths = [o.str("name"), o.str("path"), o.str("invoked_path"), o.str("argv0"), o.str("script")]
            let names = paths.compactMap(\.self).map { ($0 as NSString).lastPathComponent } + [label]
            return Program(pid: pid, names: Set(names.filter { !$0.isEmpty }), agent: AgentKind.fromProgram(label) != nil)
        }

        /// The agent that reported `owner` is in front: an agent the app knows, which is that very
        /// process or was started by it (an agent's launcher). Never a shell, `ssh` or an editor,
        /// also when the agent waits behind it, and never another process with the old one's id.
        func isAgent(of owner: ProgramStatus.Owner) -> Bool {
            front.agent && ([front] + parents).contains { $0.pid == owner.pid && $0.names.contains(owner.name) }
        }
    }
}

/// The text of a reply. Pure.
enum ReplyText {
    /// The longest reply that is typed, in characters and in bytes: one write takes all of it.
    static let limit = 4000, bytes = 16 * 1024

    /// One line without control characters, so nothing in it can act as a key or end the paste.
    static func clean(_ text: String) -> String {
        let oneLine = text.components(separatedBy: .newlines.union(CharacterSet(charactersIn: "\t"))).filter { !$0.isEmpty }.joined(separator: " ")
        return String(String.UnicodeScalarView(oneLine.unicodeScalars.filter { $0.properties.generalCategory != .control }))
            .trimmingCharacters(in: .whitespaces)
    }

    static func fits(_ text: String) -> Bool { text.count <= limit && text.utf8.count <= bytes }
}

/// Whether an agent's input shows what was pasted. It is no proof that Return is safe, only a
/// reason not to press it: an open menu ignores the paste, and Return would pick a row. Pure.
enum EchoCheck {
    /// How much of the text's end is looked for.
    static let tail = 24

    /// `after` shows the end of `text` once more than `before` did, or one more of the marks agents
    /// put in place of a long paste ("[Pasted text #1]", "[Pasted Content 1200 chars]").
    static func shows(_ text: String, before: String, after: String) -> Bool {
        let end = String(plain(text).suffix(tail)), old = plain(before), new = plain(after)
        guard !end.isEmpty else { return false }
        return count(end, in: new) > count(end, in: old) || count("[pasted", in: new) > count("[pasted", in: old)
    }

    /// Without what an input box adds when it wraps a line: spaces, line ends and its frame.
    private static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            !$0.properties.isWhitespace && !(0x2500...0x259F).contains($0.value)
        })).lowercased()
    }

    private static func count(_ part: String, in text: String) -> Int {
        text.components(separatedBy: part).count - 1
    }
}
