import RexKit
import SwiftUI

/// The second line under a computer's name where the user picks one to start on: "3 agents
/// working · 1 waiting · Busy". Words, not figures of the computer: a load that is nothing on one
/// is too much on another.
enum ComputerLoad {
    /// `states` are its agents' states, nil while they aren't known. `partly`: some panes' states
    /// weren't read yet, so no agent found doesn't mean there is none.
    static func line(states: [String?]?, partly: Bool = false, busy: Bool) -> String? {
        guard let states else { return nil }
        let counts = AgentCounts(states: states)
        var parts: [String] = []
        if counts.working > 0 { parts.append(counts.working == 1 ? "1 agent working" : "\(counts.working) agents working") }
        if counts.waiting > 0 { parts.append("\(counts.waiting) waiting") }
        if parts.isEmpty {
            // Never the busy word alone: a line that comes later would move the rows.
            if partly { return nil }
            parts = ["No agents working"]
        }
        if busy { parts.append("Busy") }
        return parts.joined(separator: " · ")
    }

    @MainActor
    static func line(_ s: ServerConnection, busy: Bool) -> String? {
        let unread = s.unreadStates
        let states = s.agentKeys.filter { !$0.exited && !unread.contains($0.blockID) }.map(\.state)
        return line(states: s.agentStatesKnown ? states : nil, partly: !unread.isEmpty, busy: busy)
    }
}

/// One computer in a menu that chooses between several. Its own view, so only it reads the agents.
struct ComputerMenuItem: View {
    @Environment(AppModel.self) private var model
    let server: ServerConnection
    let title: String
    var chosen = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if chosen { Label(title, systemImage: "checkmark") } else { Text(verbatim: title) }
            if let line = ComputerLoad.line(server, busy: model.push.readings.busy(server.id)) { Text(verbatim: line) }
        }
    }
}

extension View {
    /// Asks which of these computers are busy when the chooser between them comes into view, comes
    /// back to the front, or gets another computer. Never on a timer.
    func readsLoads(of targets: [ServerConnection], shown: Bool = true) -> some View {
        modifier(LoadReads(ids: targets.map(\.id), shown: shown))
    }
}

private struct LoadReads: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase
    let ids: [UUID]
    let shown: Bool

    private struct Look: Equatable {
        var ids: [UUID]
        var seen: Bool
    }

    func body(content: Content) -> some View {
        let look = Look(ids: ids, seen: shown && phase == .active)
        content.onChange(of: look, initial: true) { _, look in
            if look.seen { model.push.refreshLoads(look.ids) }
        }
    }
}
