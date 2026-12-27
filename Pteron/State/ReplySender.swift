import CryptoKit
import Foundation
import GlanceModel
import RexKit

/// A reply typed into a finished agent's notification, from its text to what became of it
/// (docs/notifications.md, Replying from a notification). Owned by `AppModel`.
///
/// The text is a message of the pane's Compose the whole time and has its one fate
/// (`ComposeSlot`): it is on disk before anything goes to the computer, marked as it leaves, and
/// a draft again only when nothing of it was typed. `GlanceActions.reply` types it.
@MainActor
final class ReplySender {
    enum Outcome: Equatable, Sendable {
        case sent
        /// The same reply again: the first one decides what the notification becomes.
        case again
        /// Nothing was typed, and the text is a draft in the pane.
        case kept(Kept)
        /// Nothing was typed, and there is no draft either: only the notification can hold the text.
        case lost
        /// The text was typed, its Return was not.
        case typed
        /// Nobody knows what was typed.
        case unknown
    }

    /// Why a reply is a draft now.
    enum Kept: Equatable, Sendable { case movedOn, gone, unreachable, unsure, answered, tooLong }

    /// How far one reply is, for the moment the system's time ends.
    @MainActor
    final class Progress {
        /// Runs once the text is on disk, before anything goes to the computer.
        var onSaved: (() -> Void)?
        fileprivate(set) var saved = false { didSet { if saved, !oldValue { onSaved?() } } }
        fileprivate(set) var left = false

        /// What is known when nothing more may be typed.
        var outcome: Outcome { left ? .unknown : saved ? .kept(.unreachable) : .lost }
    }

    private let compose: ComposeIntake
    private let actions: GlanceActions
    /// The session that holds a pane now, where the app knows it.
    private let holding: @MainActor (_ server: UUID, _ block: String) -> String?
    /// The replies taken since the launch.
    private var taken: Set<UUID> = []

    init(compose: ComposeIntake, actions: GlanceActions, holding: @escaping @MainActor (_ server: UUID, _ block: String) -> String?) {
        self.compose = compose
        self.actions = actions
        self.holding = holding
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
        let slot: ComposeSlot, message: ComposeDraft
        switch await compose.hold(text, id: id, for: key) {
        case .held(let s, let m):
            slot = s
            message = m
        // An earlier launch took it and ended before it was done. It is never typed again.
        case .taken(let isDraft): return isDraft ? .kept(.unreachable) : .unknown
        case .notSaved: return .lost
        }
        progress.saved = true
        let end: GlanceActions.ReplyEnd? = ReplyText.fits(text)
            ? await actions.reply(text, id: id.uuidString, to: target, mayWrite: mayWrite, leaving: {
                progress.left = true
                slot.sendLeaves(message)
            })
            : nil
        slot.sendEnded(message, end?.delivery ?? .unsent)
        await compose.flush()
        switch end {
        case .sent: return .sent
        case .typed: return .typed
        case .unknown: return .unknown
        case .movedOn: return .kept(.movedOn)
        case .gone: return .kept(.gone)
        case .unreachable: return .kept(.unreachable)
        case .unsure: return .kept(.unsure)
        case .answered: return .kept(.answered)
        case nil: return .kept(.tooLong)
        }
    }
}
