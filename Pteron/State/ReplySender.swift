import CryptoKit
import Foundation
import GlanceModel
import RexKit

/// A reply typed into a finished agent's notification, from its text to what became of it
/// (docs/notifications.md, Replying from a notification). Owned by `AppModel`.
///
/// Before anything goes to the computer the text is on disk as a draft of the pane, with a note
/// that it may have been typed (`ComposeIntake.hold`). The draft goes only when the reply is known
/// to be sent. `GlanceActions.reply` types it, and nothing ever types it a second time.
@MainActor
final class ReplySender {
    enum Outcome: Equatable, Sendable {
        case sent
        /// The same reply again, and it was sent, or the first one still decides.
        case again
        /// Nothing was typed, and the text is a draft in the pane.
        case kept(Kept)
        /// Nothing was typed, and there is no draft either: only the notification can hold the text.
        case lost
        /// The text was typed, its Return was not. A copy is a draft in the pane.
        case typed
        /// Nobody knows what was typed. A copy is a draft in the pane.
        case unknown
    }

    /// Why a reply is a draft now.
    enum Kept: Equatable, Sendable { case movedOn, gone, unreachable, unsure, noPrompt, written, cleared(seen: Bool), command, answered, tooLong, locked }

    /// How far one reply is, for the moment the system's time ends.
    @MainActor
    final class Progress {
        fileprivate(set) var saved = false
        /// Set once the keys left that clear the field for the reply: what the person is told then.
        fileprivate(set) var cleared: Kept?
        fileprivate(set) var left = false
        private(set) var told = false

        /// What is known when nothing more may be typed. The person is told this, so the copy stays
        /// whatever is heard later.
        func tell() -> Outcome {
            told = true
            return left ? .unknown : saved ? .kept(cleared ?? .unreachable) : .lost
        }
    }

    private let compose: ComposeIntake
    private let actions: GlanceActions
    /// The session that holds a pane now, where the app knows it.
    private let holding: @MainActor (_ server: UUID, _ block: String) -> String?
    /// The person answered a result: it is no new one any more.
    private let answered: @MainActor (_ server: UUID, _ block: String, ResultRef) async -> Void
    private let now: @MainActor () -> Date
    /// The replies taken since the launch.
    private var taken: Set<UUID> = []

    init(compose: ComposeIntake, actions: GlanceActions, holding: @escaping @MainActor (_ server: UUID, _ block: String) -> String?,
         answered: @escaping @MainActor (_ server: UUID, _ block: String, ResultRef) async -> Void,
         now: @escaping @MainActor () -> Date = { Date() }) {
        self.compose = compose
        self.actions = actions
        self.holding = holding
        self.answered = answered
        self.now = now
    }

    /// Names one reply: the tap (`PushAction.actionID`) and its text, the same after a relaunch.
    /// Another text on the same notification (from the watch, say) is another reply.
    static func id(tap: String, text: String) -> UUID {
        let hash = Array(SHA256.hash(data: Data("\(tap)\u{0}\(text)".utf8)))
        return UUID(uuid: (hash[0], hash[1], hash[2], hash[3], hash[4], hash[5], hash[6], hash[7],
                           hash[8], hash[9], hash[10], hash[11], hash[12], hash[13], hash[14], hash[15]))
    }

    /// Sends `text`, cleaned and not empty, to the agent whose result `target` names, once.
    /// `mayWrite` is asked before each write: false types nothing more.
    func send(_ text: String, tap: String, to target: WatchAction.Target, progress: Progress,
              mayWrite: @escaping @MainActor () -> Bool) async -> Outcome {
        guard let server = UUID(uuidString: target.server) else { return .lost }
        let id = Self.id(tap: tap, text: text)
        guard taken.insert(id).inserted else { return .again }
        let key = TerminalHostPool.Key(server: server, session: holding(server, target.block) ?? target.session, block: target.block)
        let wait = GlanceActions.waitKey(target)
        let slot: ComposeSlot, message: ComposeDraft
        switch await compose.hold(text, id: id, answering: wait, for: key, now: now()) {
        case .held(let s, let m):
            slot = s
            message = m
        // An earlier launch took it. It is never typed again; unless it was sent, a copy is there.
        case .taken(let end): return end == .sent ? .again : .unknown
        case .notSaved: return .lost
        }
        progress.saved = true
        // Whom the text is for, as far as this run gets to know.
        var agent: FrontProgram?
        let end: GlanceActions.ReplyEnd? = if !ReplyText.fits(text) {
            nil
        } else if compose.answeredEarlier(wait, now: now()) {
            .answered
        } else {
            await actions.reply(text, id: id.uuidString, to: target, mayWrite: mayWrite,
                                leaving: { progress.left = true }, clearing: { progress.cleared = .cleared(seen: $0) }, found: { agent = $0 })
        }
        let became: SavedReply.End = switch end {
        // Told already that it may not have been sent: the copy that was promised stays.
        case .sent: progress.told ? .unsure : .sent
        case .typed, .unknown: .unsure
        default: .kept
        }
        compose.replyEnded(message, became, for: agent, in: slot)
        await compose.flush()
        if end == .sent, let at = target.at { await answered(server, target.block, ResultRef(record: target.record, at: at)) }
        switch end {
        case .sent: return .sent
        case .typed: return .typed
        case .unknown: return .unknown
        case .movedOn: return .kept(.movedOn)
        case .gone: return .kept(.gone)
        case .unreachable: return .kept(.unreachable)
        case .unsure: return .kept(.unsure)
        case .noPrompt: return .kept(.noPrompt)
        case .written: return .kept(.written)
        case .cleared(let seen): return .kept(.cleared(seen: seen))
        case .command: return .kept(.command)
        case .answered: return .kept(.answered)
        case .locked: return .kept(.locked)
        case nil: return .kept(.tooLong)
        }
    }
}
