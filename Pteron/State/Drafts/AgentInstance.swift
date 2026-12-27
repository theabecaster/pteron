import Foundation
import RexKit

/// One run of an agent in a pane: the program in front, by its process. Text meant for an agent
/// goes to this one only, never to the shell it left behind or to the next agent.
struct AgentInstance: Codable, Equatable, Sendable {
    var pid: Int
    var name: String

    init(pid: Int, name: String) {
        self.pid = pid
        self.name = name
    }

    /// Nil when the program in front isn't known to be an agent: by its name, or by a status
    /// record that it wrote.
    init?(_ m: BlockMeta) {
        guard m.isShell, !m.exited, let pid = m.foregroundPID, let name = m.foreground, !ProcessNames.isShell(name),
              AgentKind.fromProgram(name) != nil || m.statuses.values.contains(where: { $0.ownerPID == pid }) else { return nil }
        self.init(pid: pid, name: name)
    }
}

extension ServerConnection {
    /// The agent in front in a pane now. Nil too while that isn't known.
    func agent(in block: String) -> AgentInstance? {
        #if DEBUG
        if ChangesDemo.isOn { return ChangesDemo.agent }
        #endif
        return agentStatesKnown ? currentMeta(block).flatMap(AgentInstance.init) : nil
    }
}
