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

extension ServerConnection {
    /// Which programs are in front is known now: connected, and read since.
    var programsKnown: Bool { phase == .online && synced && !waking }

    /// The agent in front in a pane whose messages may be listed (`MessageRule`). Nil in doubt:
    /// also while the pane's program or its statuses weren't read since anything may have been
    /// missed, or that read failed.
    func agentInFront(_ block: String) -> FrontProgram? {
        guard programsKnown, agentsCurrent, knownMeta[block]?.isSuperset(of: [.foreground, .statuses]) == true,
              let meta = currentMeta(block), MessageRule.lists(meta) else { return nil }
        return FrontProgram(meta)
    }
}
