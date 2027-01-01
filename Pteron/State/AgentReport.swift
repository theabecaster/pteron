import Foundation
import GlanceModel
import RexKit

/// What an agent's row reports, as far as Enter or Interrupt from its swipe depends on it. The
/// swipe's buttons hold the report the row showed; once the pane has another one they type
/// nothing (docs/sidebar.md, Agents mode).
struct AgentReport: Hashable {
    /// Moves with every change of a state seen in the pane, and whenever changes may have been
    /// missed (a reconnect, a gap in the events, a trip to the background). Equal runs mean the
    /// agent went on without a break, which the server itself never says.
    struct Run: Hashable {
        var seen = 0
        var missed = 0
    }

    /// The id of the pane's top status record. Empty only for a wait that its report names
    /// (`WatchAction.Target.isNamed`).
    var record: String
    /// True: it waits for the person. False: it works.
    var waits: Bool
    /// What it waits for (`ActionGuard.fingerprint`). Nil while it works: its words change all
    /// the time and mean nothing here.
    var fp: String?
    /// Which report of the record it is (`ProgramStatus.reportedAt`).
    var at: String?
    var run: Run

    /// Nil when there is nothing to act on: no agent that waits or works, a record
    /// nothing names, or a program that has exited.
    init?(_ meta: BlockMeta?, run: Run) {
        guard let meta, !meta.exited, let top = GlanceSource.current(meta),
              WatchAction.Target.isNamed(record: top.record, at: top.at),
              top.state == ActionGuard.waiting || top.state == ActionGuard.working else { return nil }
        record = top.record
        waits = top.state == ActionGuard.waiting
        fp = waits ? top.fingerprint : nil
        at = top.at
        self.run = run
    }

    /// The same for `GlanceActions`. A working agent has no wait to name, so its run stands in
    /// for the fingerprint: `ActionGuard.allows` never passes it, and a later run is another one.
    func target(server: UUID, session: String, block: String) -> WatchAction.Target {
        WatchAction.Target(server: server.uuidString, session: session, block: block, record: record,
                           fp: fp ?? "working \(run.missed).\(run.seen)", at: at)
    }
}

/// Enter and Interrupt from an agent's row, checked against the report the row showed.
@MainActor
enum AgentRowGuard {
    /// Why an action for `report` may not be typed now: the agent moved on (`.refused`), or its
    /// pane can't be reached as it was shown (`.unsent`). Nil: it may.
    ///
    /// - `serial`: the connection at the tap. A later one may have missed something.
    /// - `only`: a test launch's session label; only that session's panes are typed into,
    ///   wherever the pane is now.
    /// - `onScreen`: a pane on screen shows it, the active one or not, so its typing goes through its
    ///   stream. Without that stream nothing is typed past it.
    static func refusal(_ report: AgentReport, block: String, on server: ServerConnection, serial: Int,
                        only: String?, onScreen: Bool) -> TerminalStream.Delivery? {
        guard server.control.state == .connected, server.connectionSerial == serial, server.agentsCurrent,
              !server.unreadStates.contains(block) else { return .unsent }
        guard let sid = server.session(holding: block) else { return .refused }
        if let only, server.sessions.first(where: { $0.id == sid })?.label != only { return .refused }
        guard server.newestReport(block) == report else { return .refused }
        guard let stream = server.control.stream(block: block) else { return onScreen ? .unsent : nil }
        // Also when its turn in the queue comes: the fence may have gone up since.
        return stream.isCurrent ? nil : .unsent
    }

    /// What to say of how it ended. Nil when it was typed: the row shows what comes of it.
    static func notice(_ answer: GlanceActions.Answer, connected: Bool, computer: String) -> String? {
        switch answer {
        case .fresh(.sent), .repeated: nil
        case .fresh(.changed): Messages.agentMovedOn
        case .answered: Messages.keyJustSent
        case .fresh(.unreachable): connected ? Messages.stillReconnecting : Messages.notReached(computer)
        case .fresh(.unconfirmed): Messages.unconfirmed
        }
    }
}
