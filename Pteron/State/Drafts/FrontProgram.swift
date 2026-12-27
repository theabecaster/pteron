import Foundation
import RexKit

/// The program in front in a pane, told apart from the next one: a message or a file goes to the
/// one the person saw and to no other. A server that doesn't tell processes leaves the name alone.
struct FrontProgram: Equatable, Sendable {
    var pid: Int?
    var name: String?
    var exited: Bool

    init(_ meta: BlockMeta?) {
        pid = meta?.foregroundPID
        name = meta?.foreground
        exited = meta?.exited ?? false
    }
}

/// Why what was on its way was turned down when its turn to leave came; nil when it wasn't.
@MainActor
final class TurnedDown {
    var why: String?
}

/// An agent in front whose messages may be listed (docs/terminal.md, Recent Messages), as the app
/// knows it at one moment.
struct FrontAgent: Equatable, Sendable {
    var program: FrontProgram
    /// The record that tells its state, nil when it reported none, and all of the pane's.
    var record: String?
    var records: Set<String>
    /// `FrontDoubts.last` of the pane then.
    var doubt: Int

    /// The same agent all along since `earlier`: nothing came between that could have put another
    /// program, or a question for a password, in front.
    func isStill(_ earlier: FrontAgent) -> Bool {
        program == earlier.program && doubt == earlier.doubt && earlier.record.map(records.contains) != false
    }
}

/// When something last made what is known of the panes' programs doubtful, counted.
struct FrontDoubts {
    private(set) var count = 0
    private var allMissed = 0
    private var missedAt: [String: Int] = [:], changedAt: [String: Int] = [:]

    /// Events of every pane may have been missed: a new connection, a gap, a trip to the background.
    mutating func missedAny() {
        count += 1
        allMissed = count
        missedAt = [:]
        changedAt = [:]
    }

    /// An event of the pane never came whole.
    mutating func missed(_ block: String) {
        count += 1
        missedAt[block] = count
    }

    /// Another program is in front, or the one there asks for a sign-in.
    mutating func changed(_ block: String) {
        count += 1
        changedAt[block] = count
    }

    /// An answer of the server to what was asked at `count` may be older than what was missed.
    func mayPredate(_ block: String, askedAt count: Int) -> Bool { max(allMissed, missedAt[block] ?? 0) > count }

    func last(_ block: String) -> Int { max(allMissed, missedAt[block] ?? 0, changedAt[block] ?? 0) }
}

extension ServerConnection {
    /// Which programs are in front is known now: connected, and read since.
    var programsKnown: Bool { phase == .online && synced && !waking }

    /// The agent in front in a pane whose messages may be listed (`MessageRule`). Nil in doubt:
    /// also while the pane's program or its statuses weren't read since anything may have been
    /// missed, or that read failed.
    func agentInFront(_ block: String) -> FrontAgent? {
        guard programsKnown, agentsCurrent, metaKnown(block), let meta = currentMeta(block), meta.foregroundPID != nil,
              MessageRule.lists(meta) else { return nil }
        return FrontAgent(program: FrontProgram(meta), record: meta.topRecord?.id, records: Set(meta.statuses.keys), doubt: frontDoubts.last(block))
    }

    /// Whether `agent` was in front all along until now, after a message to it arrived. The events
    /// alone don't say: the pane may show a shell before the server tells that the agent ended.
    /// So its program is read once more, now. That is one call; the statuses are the ones heard
    /// by the time it answers.
    func isStillInFront(_ agent: FrontAgent, _ block: String) async -> Bool {
        func isStill() -> Bool { agentInFront(block)?.isStill(agent) == true }
        guard isStill(), let sid = session(holding: block),
              let read = await readProcess(sid, block, creator: blockInfo(session: sid, block: block)?.creator ?? "") else { return false }
        return !read.exited && read.pid == agent.program.pid && read.name == agent.program.name && isStill()
    }
}
