import Foundation
import GlanceModel
import Observation
import RexKit

/// What the app says about an agent's last answer.
enum AnswerCopy {
    static let title = "Last Answer"
    /// Beacon's own sentence for every reason it has, and it tells none.
    static let unavailable = "The answer can't be read. Open the pane to see it."
    static let movedOn = "The agent has moved on."
    static let cut = "This answer is long, and its end is left out here. The pane has all of it."
    static let busy = "Another answer is being read. Try again in a moment."
    static let notNext = "This agent's next answer can be shown here, once it has finished. The one it gave before now is in its pane."
    static let ask = "Pteron can show an agent's last answer as plain text. Beacon reads it on this computer only when you ask, and doesn't keep it."

    static func askTitle(_ computer: String) -> String { "Read Answers From \(computer)?" }
    static func lost(_ computer: String) -> String { "Couldn't read the answer from \(computer)." }
    /// Beacon holds nothing for this phone any more.
    static func forgotten(_ computer: String) -> String { "\(Brand.beaconName) on \(computer) doesn't know this \(DeviceWord.current) any more. The answer is in the pane." }
    static func allowing(_ computer: String) -> String { "\(computer) takes a code from this \(DeviceWord.current) here. It is typed without being shown." }
    static func notAllowed(_ computer: String) -> String { "Couldn't allow it on \(computer). Try again." }
    static func unsupported(_ computer: String) -> String { "This can't be allowed on \(computer) from here. Update Rex and Beacon there." }
}

/// Whether a finished turn is still what its pane says.
enum AnswerStanding: Equatable {
    case same
    /// The computer can't be asked now. What was said last stands.
    case unknown
    /// The agent works again, said something else, or is gone.
    case moved
}

/// One look at an agent's last answer, from the tap to the sheet's end. It holds the only copy of the
/// text there is in the app, and lets go of it when the sheet closes, the agent moves on, the
/// computer goes or the app locks. Nothing of it is ever written, logged or handed on, but by the
/// person's own Copy and Reply.
@MainActor
@Observable
final class LastAnswer {
    enum Phase: Equatable {
        /// This phone isn't allowed yet. `problem`: why the last try didn't work.
        case permission(problem: String?)
        /// `tab`: where the computer takes the code, once it is open. The person sees it.
        case allowing(tab: AllowTab?)
        /// Allowed now. Beacon can tell only of turns that begin after that.
        case allowed
        case reading
        case shown(AnswerText, cut: Bool)
        /// It may work the next time.
        case failed(String)
        /// Another try can't work.
        case onlyInPane(String)
        case movedOn
        case closed
    }

    /// What it needs of the app. Tests put their own here.
    struct Parts {
        var isAllowed: () -> Bool
        var ask: (AnswerPlace) async -> Result<JSONObject, HelperFailure>?
        var allow: (_ opened: @escaping @MainActor (AllowTab) -> Void) async -> AllowOutcome
        var standing: (AnswerPlace) -> AnswerStanding
        /// Which connection to the computer this is.
        var connection: () -> Int
    }

    let place: AnswerPlace
    /// The agent, and where it runs.
    let agent: String
    let detail: String
    let computer: String
    private(set) var phase: Phase = .reading
    /// Takes the person to the pane, with a sentence that says why.
    @ObservationIgnored var toPane: (String?) -> Void = { _ in }
    @ObservationIgnored private let parts: Parts
    @ObservationIgnored private(set) var work: Task<Void, Never>?
    /// The connection the answer was asked on.
    @ObservationIgnored private var askedOn: Int?

    init(place: AnswerPlace, agent: String, detail: String, computer: String, parts: Parts) {
        self.place = place
        self.agent = agent
        self.detail = detail
        self.computer = computer
        self.parts = parts
    }

    /// Observed by the sheet, which tells `standingChanged`.
    var standing: AnswerStanding { parts.standing(place) }

    func start() {
        if parts.isAllowed() { read() } else { phase = .permission(problem: nil) }
    }

    func read() {
        guard phase != .closed else { return }
        work?.cancel()
        guard standing != .moved else { return drop() }
        phase = .reading
        work = Task {
            askedOn = parts.connection()
            let answer = await parts.ask(place)
            guard !Task.isCancelled, isStillItsTurn() else { return }
            switch answer {
            case .success(let o)?:
                guard let raw = o.str("text"), raw.utf8.count <= AnswerText.limit else { return toPane(AnswerCopy.unavailable) }
                let text = await Task.detached(priority: .userInitiated) { AnswerText(raw) }.value
                guard !Task.isCancelled else { return }
                guard !text.blocks.isEmpty else { return toPane(AnswerCopy.unavailable) }
                guard isStillItsTurn() else { return }
                phase = .shown(text, cut: o.bool("cut") ?? false)
            case .failure(let f)?: refused(f.code)
            case nil: phase = .failed(AnswerCopy.lost(computer))
            }
        }
    }

    /// An answer is for the turn it was asked about, on the connection it was asked on, or for nobody:
    /// asked each time after something was waited for, and by the sheet right before the text is on
    /// the screen. What isn't known counts as another turn.
    func isStillItsTurn() -> Bool {
        switch standing {
        case .moved: drop()
        case .same where parts.connection() == askedOn: return true
        case .same, .unknown: phase = .failed(AnswerCopy.lost(computer))
        }
        return false
    }

    private func refused(_ code: String) {
        switch code {
        case "not_allowed": phase = .permission(problem: nil)
        case "busy": phase = .failed(AnswerCopy.busy)
        case "not_registered": phase = .onlyInPane(AnswerCopy.forgotten(computer))
        case "not_available", "not_supported", "bad_request": toPane(AnswerCopy.unavailable)
        default: phase = .failed(AnswerCopy.lost(computer))
        }
    }

    func allow() {
        guard case .permission = phase else { return }
        phase = .allowing(tab: nil)
        work = Task {
            let outcome = await parts.allow { [weak self] tab in
                if let self, self.phase == .allowing(tab: nil) { self.phase = .allowing(tab: tab) }
            }
            guard !Task.isCancelled else { return }
            phase = switch outcome {
            case .allowed: .allowed
            case .unsupported: .permission(problem: AnswerCopy.unsupported(computer))
            case .failed: .permission(problem: AnswerCopy.notAllowed(computer))
            }
        }
    }

    /// The pane says something else now, or its computer went away or came back.
    func standingChanged() {
        guard standing == .moved else { return }
        switch phase {
        case .reading, .shown, .failed: drop()
        // These are about the computer, not about this turn.
        case .permission, .allowing, .allowed, .onlyInPane, .movedOn, .closed: break
        }
    }

    private func drop() {
        work?.cancel()
        phase = .movedOn
    }

    /// The sheet is gone, or the app locks.
    func close() {
        work?.cancel()
        phase = .closed
    }
}

extension ServerConnection {
    /// The finished turn a pane shows, where the computer's Beacon said that it can read this agent's
    /// answers. Nil anywhere else, also for an agent that failed: its error is no answer. Nothing is
    /// asked to tell this.
    func answerPlace(session: String, block: String) -> AnswerPlace? {
        guard let readable = push?.agentAccess(id)?.readable, agentStatesKnown, !unreadStates.contains(block),
              let b = blockInfo(session: session, block: block), b.isTerminal, isLocal(b),
              let meta = meta[block], !meta.exited, meta.foreground.map(ProcessNames.isRemoteWrapper) != true,
              let turn = finished(meta, session: session, block: block), readable.contains(turn.app) else { return nil }
        return turn
    }

    /// With the newest report's own time: Beacon answers for that one only, also where the pane goes on
    /// showing the first of several that said the same.
    private func finished(_ meta: BlockMeta, session: String, block: String) -> AnswerPlace? {
        guard let top = meta.topRecord, top.status.state == "done", let at = top.status.reportedAt, let app = top.status.app else { return nil }
        let again = saidAgain[block]?[top.id].flatMap { $0.shown == at ? $0.newest : nil }
        return AnswerPlace(session: session, block: block, record: top.id, at: again ?? at, app: app)
    }

    /// Whether `place` is still what its pane says. Reads the coalesced state, so a view that calls it
    /// follows the pane, and goes by the newest there is.
    func standing(of place: AnswerPlace) -> AnswerStanding {
        let shown = meta[place.block]
        guard agentStatesKnown, !unreadStates.contains(place.block) else { return .unknown }
        guard session(holding: place.block) == place.session, let now = currentMeta(place.block) ?? shown, !now.exited,
              finished(now, session: place.session, block: place.block) == place else { return .moved }
        return .same
    }
}
