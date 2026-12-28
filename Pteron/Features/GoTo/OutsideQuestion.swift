import Foundation
import RexKit

/// The one question this phone holds without showing it: one that an action asked which someone
/// else ran (at the Mac, in a script), or one of the phone's own that came while the person was
/// typing. It decides which are taken, when the notice is due and what is kept for later. Pure, so
/// it is tested; `GoToCenter` shows and answers.
///
/// The server never says who ran an action, so most of these are answered at the Mac right now:
/// the rules keep the phone quiet, and it never opens anything by itself.
struct OutsideQuestion {
    /// What `offer` looks at besides the question.
    struct Situation {
        /// The connection has prompts (revision 17).
        var supported = true
        var isSample = false
        /// The app is in front, unlocked, with the agent board down.
        var inFront = true
        /// A question is on screen.
        var asking = false
    }

    /// The text typed and the items checked before Not Now.
    struct Draft: Equatable {
        var text: String
        var checked: Set<String>
    }

    /// One answered at once at the Mac never shows here.
    static let quietStart: TimeInterval = 2
    /// Less time than this left is too little to answer in.
    static let leastTime: TimeInterval = 5
    /// How long an action's next questions stay away after Not Now.
    static let quietAfterNotNow: TimeInterval = 600
    static let mostPerMinute = 3

    private struct Source: Hashable {
        var server: UUID
        var action: String
    }

    private(set) var held: PalettePrompt?
    /// When its notice may show; nil once it has, or with nothing held.
    private(set) var noticeDue: Date?
    private(set) var draft: Draft?
    private var quiet: [Source: Date] = [:]
    private var taken: [UUID: [Date]] = [:]

    /// Whether to take a question no run of this phone owns. False: it is declined, which takes
    /// only this app out of it.
    mutating func offer(_ r: PromptRequest, server: UUID, title: String, _ now: Date, in s: Situation) -> Bool {
        guard s.supported, !s.isSample, s.inFront, !s.asking, held == nil, !r.isPaneQuestion, let action = r.action,
              let p = PalettePrompt(r, serverID: server, source: .elsewhere(action), actionTitle: title),
              p.deadline.timeIntervalSince(now) > Self.leastTime else { return false }
        if let until = quiet[Source(server: server, action: action)], now < until { return false }
        let recent = (taken[server] ?? []).filter { now.timeIntervalSince($0) < 60 }
        guard recent.count < Self.mostPerMinute else { return false }
        taken[server] = recent + [now]
        hold(p, noticeAt: now.addingTimeInterval(Self.quietStart))
        return true
    }

    /// Holds one of the phone's own that must not open now; its notice is due at once.
    mutating func hold(_ p: PalettePrompt, noticeAt: Date) {
        held = p
        noticeDue = noticeAt
        draft = nil
    }

    mutating func noticeShown() { noticeDue = nil }

    /// Not Now: it stays held, and its action's next questions stay away for a while.
    mutating func notNow(_ draft: Draft, now: Date) {
        guard let p = held, case .elsewhere(let action) = p.source else { return }
        self.draft = draft
        noticeDue = nil
        quiet = quiet.filter { $0.value > now }
        quiet[Source(server: p.serverID, action: action)] = now.addingTimeInterval(Self.quietAfterNotNow)
    }

    /// It ended, or goes: nothing is held any more.
    @discardableResult
    mutating func drop() -> PalettePrompt? {
        defer { held = nil; noticeDue = nil; draft = nil }
        return held
    }

    // MARK: Words

    /// "Deploy asks: Branch name", with the computer's name when there are several.
    static func notice(_ p: PalettePrompt, computer: String?) -> String {
        let action = LabelText.clean(p.actionTitle, limit: 40)
        let place = computer.map { " on \(LabelText.clean($0, limit: 40))" } ?? ""
        return "\(action)\(place) asks: \(LabelText.clean(p.title, limit: 80))"
    }

    /// The palette row that opens it.
    static func row(_ p: PalettePrompt) -> String { "Answer “\(LabelText.clean(p.title, limit: 80))”" }

    /// Why the question on screen went, for one from elsewhere. `reason` is
    /// `client_prompt_ended`'s: `answered` is also a cancel on another device.
    static func ended(_ p: PalettePrompt, reason: String) -> String {
        switch reason {
        case "answered": "Answered or cancelled on another device."
        case "timeout": "That question timed out."
        default: "\(LabelText.clean(p.actionTitle, limit: 40)) stopped asking."
        }
    }

    static let over = "That question already ended."
    static let connectionDropped = "The question closed: the connection dropped."
}
