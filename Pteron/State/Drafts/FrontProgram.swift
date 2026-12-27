import Foundation
import RexKit

/// The program in front in a pane, told apart from the next one: a message or a file goes to the
/// one the person saw and to no other. A server that doesn't tell processes leaves the name alone.
struct FrontProgram: Codable, Equatable, Sendable {
    var pid: Int?
    var name: String?
    var exited: Bool

    init(_ meta: BlockMeta?) {
        pid = meta?.foregroundPID
        name = meta?.foreground
        exited = meta?.exited ?? false
    }

    init(pid: Int, name: String) {
        (self.pid, self.name, exited) = (pid, name, false)
    }

    /// The run of an agent in a pane, for text meant for that one only. Nil when the program in
    /// front isn't known to be one: by its name, or by a status record that this very process wrote.
    static func agent(_ m: BlockMeta) -> FrontProgram? {
        guard m.isShell, !m.exited, let pid = m.foregroundPID, let name = m.foreground, !ProcessNames.isShell(name),
              AgentKind.fromProgram(name) != nil || m.statuses.values.contains(where: { $0.ownerPID == pid && $0.ownerName == name })
        else { return nil }
        return FrontProgram(pid: pid, name: name)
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

    /// The agent in front in a pane now. Nil too while that isn't known.
    func agent(in block: String) -> FrontProgram? {
        #if DEBUG
        if ChangesDemo.isOn { return ChangesDemo.agent }
        #endif
        return agentStatesKnown ? currentMeta(block).flatMap(FrontProgram.agent) : nil
    }
}
