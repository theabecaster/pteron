import Foundation
import RexKit

/// The tasks whose agent hasn't shown yet that it has the message, and the messages that came
/// back (docs/new-task.md). In memory only: until an agent has its message it is the draft of the
/// pane's Compose, which is on disk (`ComposeIntake`). Nothing is ever sent from here.
@MainActor
final class PendingTasks {
    private struct Pending {
        var server: UUID
        var block: String
        var message: String
        /// The message went along with the launch. Otherwise Compose has the only copy.
        var passed: Bool
        var slot: ComposeSlot
        var started: Date
    }

    /// An agent that ends this soon after its start never got to the message.
    static let launchWindow: TimeInterval = 15

    private var pending: [Pending] = []
    /// By computer; nil holds what was written before one was chosen.
    private var unsent: [UUID?: String] = [:]
    /// The clock. Tests put their own here.
    var now: () -> Date = Date.init

    var count: Int { pending.count }

    /// A task started in `block`: its message is the draft in the pane's Compose, `slot`.
    func started(_ message: String, passed: Bool, server: UUID, block: String, slot: ComposeSlot) {
        pending.append(Pending(server: server, block: block, message: message, passed: passed, slot: slot, started: now()))
    }

    /// News of a pane: a status, or its program's end.
    func heard(server: UUID, block: String, _ meta: BlockMeta) {
        guard let i = pending.firstIndex(where: { $0.server == server && $0.block == block }) else { return }
        // A status says nothing of a message the agent was never given: that one is followed on.
        if pending[i].passed, Self.hasMessage(meta) {
            let task = pending.remove(at: i)
            task.slot.wasDelivered(task.message)
        } else if meta.exited {
            ended(pending.remove(at: i))
        }
    }

    /// The pane closed. `unseen`: before the app ever saw it, so its message comes back however
    /// late that is known.
    func closed(server: UUID, block: String, unseen: Bool = false) {
        guard let i = pending.firstIndex(where: { $0.server == server && $0.block == block }) else { return }
        ended(pending.remove(at: i), unseen: unseen)
    }

    /// The server's views changed: a pane that was in one and is in none now closed, maybe while
    /// the connection was down.
    func viewsChanged(on server: ServerConnection, old: [String: SessionView]) {
        for task in pending where task.server == server.id {
            guard let sid = old.first(where: { $0.value.windowContaining(block: task.block) != nil })?.key,
                  !server.views.values.contains(where: { $0.windowContaining(block: task.block) != nil }) else { continue }
            // A session still listed that couldn't be read: its view comes back.
            if server.views[sid] == nil, server.sessions.contains(where: { $0.id == sid }) { continue }
            closed(server: task.server, block: task.block)
        }
    }

    /// Any status but idle says that the agent runs with its message. Waiting for a sign-in
    /// doesn't: whether a message outlives that is unknown.
    static func hasMessage(_ meta: BlockMeta) -> Bool {
        guard let top = meta.topStatus else { return false }
        return top.state != "idle" && top.waitingFor != "auth"
    }

    private func ended(_ task: Pending, unseen: Bool = false) {
        // A draft that was sent or edited is the person's: it stays where it is.
        guard unseen || now().timeIntervalSince(task.started) < Self.launchWindow, task.slot.text == task.message else { return }
        keep(task.message, for: task.server)
        if !task.slot.open { task.slot.text = "" }
    }

    // MARK: Messages for the next sheet

    /// The next New Task on `server` opens with `message`, after any that waits there already.
    func keep(_ message: String, for server: UUID?) {
        guard !message.isEmpty, unsent[server] != message else { return }
        unsent[server] = [unsent[server], message].compactMap { $0 }.joined(separator: "\n\n")
    }

    func takeUnsent(for server: UUID?) -> String? {
        let back = [unsent.removeValue(forKey: nil), server.flatMap { unsent.removeValue(forKey: $0) }].compactMap { $0 }
        return back.isEmpty ? nil : back.joined(separator: "\n\n")
    }
}
