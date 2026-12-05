import GlanceModel
import RexKit

/// A session's agents in one state, as the session pickers show it beside the session's name:
/// the session chip's popover and the palette's session rows (docs/tab-mode.md, docs/goto.md).
/// The top state is the most urgent of its panes', as a tab's badge is of its panes'.
struct SessionState: Equatable, Sendable {
    /// The most urgent state of its agents (`ProgramStatus.rank`); nil with none, or none known.
    var top: String?
    /// Its agents that wait for the user.
    var waiting = 0
    /// What they wait for, when every one of them waits for the same thing.
    var why: String?

    /// Each session's state from one computer's agents, by session id, in one pass. Sessions
    /// without an agent are left out. Session ids are a computer's own: callers group per
    /// computer, so equal ids on two computers never mix.
    static func bySession(_ keys: [AgentKey]) -> [String: SessionState] {
        var out: [String: SessionState] = [:]
        for k in keys {
            var s = out[k.sessionID] ?? SessionState()
            if ProgramStatus.rank(k.state) > ProgramStatus.rank(s.top) { s.top = k.state }
            if k.state == "blocked" {
                // The first one's reason, kept only while every later one says the same.
                if s.waiting == 0 { s.why = k.why } else if s.why != k.why { s.why = nil }
                s.waiting += 1
            }
            out[k.sessionID] = s
        }
        return out
    }

    /// What the pickers show for a computer's sessions: nil while its states aren't known
    /// (`ServerConnection.agentStatesKnown`), and without the panes whose statuses weren't read
    /// since the latest connect (`ServerConnection.unreadStates`), whose last known state may
    /// be from before it.
    @MainActor
    static func shown(_ server: ServerConnection) -> [String: SessionState]? {
        guard server.agentStatesKnown else { return nil }
        let unread = server.unreadStates
        return bySession(unread.isEmpty ? server.agentKeys : server.agentKeys.filter { !unread.contains($0.blockID) })
    }

    /// The state in the app's words: one waiting agent's reason ("Needs your permission"), a
    /// count of several ("2 waiting"), "Error", "Working", "Done". Nil when idle or unknown.
    var words: String? {
        switch top {
        case "blocked": waiting > 1 ? "\(waiting) waiting" : WatchScreen.words(why: why)
        case "error": "Error"
        case "working": "Working"
        case "done": "Done"
        default: nil
        }
    }

    /// The same, as VoiceOver reads it after the session's name: "needs your permission",
    /// "2 agents waiting".
    var spoken: String? {
        guard let words else { return nil }
        if top == "blocked", waiting > 1 { return "\(waiting) agents waiting" }
        return words.prefix(1).lowercased() + words.dropFirst()
    }
}
