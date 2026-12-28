import Foundation
import GlanceModel
import Observation
import RexKit

/// What the app says about answering an agent's request.
enum ChoiceCopy {
    static let menuTitle = "Answer"
    static let sent = "Sent."
    static let answered = "Already answered."
    static let ended = "No longer waiting. Check the pane."
    static let unsure = "It may have been answered. Look in the pane."
    static let onlyInPane = "Answer this one in the pane."
    static let partly = "Part of this can't be shown here. Answer it in the pane."
    static let everywhere = "Every place in the file"
    static let next = "Allowed. The next request can be answered here. This one is in its pane."
    /// The app locked before it left.
    static let notSent = "Your answer wasn't sent."

    static func unreached(_ computer: String) -> String { "Couldn't reach \(computer)." }
    static func says(_ agent: String) -> String { "\(agent) says" }
    static func hasQuestion(_ agent: String) -> String { "\(agent) has a question" }
}

/// What the person has filled in for an agent's questions.
struct ChoiceForm: Equatable {
    private(set) var picked: [String: Set<String>] = [:]
    /// The questions whose answer is, or has with it, the person's own words.
    private(set) var other: Set<String> = []
    private(set) var texts: [String: String] = [:]

    func isPicked(_ option: String, _ q: AgentChoice.Question) -> Bool { picked[q.id]?.contains(option) == true }
    func text(_ q: AgentChoice.Question) -> String { texts[q.id] ?? "" }

    /// One choice takes the place of another, and of the person's own words, which stay in their field.
    mutating func pick(_ option: String, _ q: AgentChoice.Question) {
        guard q.multiple else {
            picked[q.id] = [option]
            other.remove(q.id)
            return
        }
        if isPicked(option, q) { picked[q.id]?.remove(option) } else { picked[q.id, default: []].insert(option) }
    }

    /// The mark beside the field.
    mutating func pickOther(_ q: AgentChoice.Question) {
        if q.multiple, other.contains(q.id) {
            other.remove(q.id)
        } else {
            other.insert(q.id)
            if !q.multiple { picked[q.id] = nil }
        }
    }

    mutating func write(_ text: String, _ q: AgentChoice.Question) {
        guard text != self.text(q) else { return }
        texts[q.id] = text
        if text.allSatisfy(\.isWhitespace) {
            other.remove(q.id)
        } else if !other.contains(q.id) {
            pickOther(q)
        }
    }

    /// Nil until every question has an answer the agent takes.
    func answer(to choice: AgentChoice) -> ChoiceAnswer? {
        let answer = ChoiceAnswer.answers(choice.questions.map { q in
            .init(question: q.id, options: q.options.map(\.id).filter { isPicked($0, q) }, text: other.contains(q.id) ? text(q) : nil)
        })
        return answer.json(for: choice) == nil ? nil : answer
    }
}

/// One look at one request of an agent, from the tap to the sheet's end. What it shows is never replaced by
/// another request, and an answer goes to the request on the sheet or to none. The request is only here,
/// in memory: never written, logged or handed on.
@MainActor
@Observable
final class ChoiceLook {
    enum Phase: Equatable {
        /// This phone isn't allowed yet. `problem`: why the last try didn't work.
        case permission(problem: String?)
        /// `tab`: where the computer takes the code, once it is open. The person sees it.
        case allowing(tab: AllowTab?)
        /// Allowed now, and there is nothing to answer here yet. `note`: what Beacon couldn't change.
        case allowed(note: String?)
        case reading
        /// The computer couldn't be asked. Another try asks again.
        case unread
        case asking(AgentChoice)
        case sending(AgentChoice)
        /// It is certain that nothing was done with this answer. Only the person sends it again.
        case unsent(AgentChoice, ChoiceAnswer)
        case answered
        case ended
        case unsure
        case onlyInPane
        case closed
    }

    /// What it needs of the app. Tests put their own here.
    struct Parts {
        /// Nil: not known now.
        var isAllowed: () -> Bool?
        var offer: () -> AgentAccess.Offer
        var allow: (AgentAccess.Offer, _ opened: @escaping @MainActor (AllowTab) -> Void) async -> AllowOutcome
        var read: (ChoiceQuery) async -> ChoiceRead
        var answer: (AgentChoice, ChoiceAnswer, _ mayLeave: @escaping @MainActor () -> Bool) async -> ChoiceEnd
        /// Whether the pane's agent waits, asked now. Nil: not known.
        var stillWaits: @MainActor () async -> Bool? = { false }
        /// The computer is still the app's.
        var isThere: () -> Bool = { true }
        var now: () -> ContinuousClock.Instant = { .now }
    }

    /// Buttons take a touch only once the sheet has stood still this long, so none meant for what was
    /// there before allows anything.
    static let stillness = Duration.milliseconds(500)

    let query: ChoiceQuery
    /// The agent, and where it runs.
    let agent: String
    /// The tab it is in. Empty when it isn't known.
    let tab: String
    let computer: String
    private(set) var phase: Phase
    /// What the question on the sheet names, and so what Allow asks for.
    private(set) var offer = AgentAccess.Offer.all
    var form = ChoiceForm()
    /// The answer is given: the sheet goes.
    @ObservationIgnored var onSent: () -> Void = {}
    /// How an answer ended whose sheet was closed meanwhile.
    @ObservationIgnored var onLate: (ChoiceEnd) -> Void = { _ in }
    @ObservationIgnored private let parts: Parts
    @ObservationIgnored private(set) var work: Task<Void, Never>?
    /// The sheet is all the way up.
    @ObservationIgnored private var isUp = false
    @ObservationIgnored private var still: ContinuousClock.Instant?
    /// The app locked or the computer went: nothing leaves any more.
    @ObservationIgnored private var isStopped = false

    init(query: ChoiceQuery, agent: String, tab: String, computer: String, parts: Parts) {
        self.query = query
        self.agent = agent
        self.tab = tab
        self.computer = computer
        self.parts = parts
        phase = .reading
    }

    /// The request on the sheet.
    var choice: AgentChoice? {
        switch phase {
        case .asking(let choice), .sending(let choice), .unsent(let choice, _): choice
        default: nil
        }
    }

    /// Observed by the sheet, which closes with its computer.
    var isThere: Bool { parts.isThere() }

    func start() {
        guard phase == .reading, work == nil else { return }
        if parts.isAllowed() == false { askPermission() } else { read() }
    }

    private func askPermission() {
        offer = parts.offer()
        phase = .permission(problem: nil)
    }

    private func read() {
        phase = .reading
        work = Task {
            let read = await parts.read(query)
            // A notification's request was open once. A pane that waits for something Beacon doesn't know of
            // is not answered.
            guard case .ask = query, case .none = read else { return show(read) }
            let end = await ChoiceEnd.ended.checked(parts.stillWaits)
            if phase == .reading { over(end) }
        }
    }

    /// Nothing can be answered here any more.
    private func over(_ end: ChoiceEnd) {
        phase = switch end {
        case .answered: .answered
        case .ended: .ended
        case .unsure: .unsure
        default: .onlyInPane
        }
    }

    private func show(_ read: ChoiceRead) {
        guard phase == .reading else { return }
        switch read {
        case .choice(let choice): ask(choice)
        case .none, .onlyInPane: phase = .onlyInPane
        case .notAllowed: askPermission()
        case .unreached: phase = .unread
        }
    }

    private func ask(_ choice: AgentChoice) {
        form = ChoiceForm()
        phase = .asking(choice)
        moved()
    }

    // MARK: Allowing

    func allow() {
        guard case .permission = phase else { return }
        phase = .allowing(tab: nil)
        work = Task {
            let outcome = await parts.allow(offer) { tab in
                if self.phase == .allowing(tab: nil) { self.phase = .allowing(tab: tab) }
            }
            guard case .allowing = phase else { return }
            guard case .allowed(let note) = outcome else {
                phase = .permission(problem: AccessCopy.problem(outcome, computer))
                return
            }
            guard note == nil else { return phase = .allowed(note: note) }
            // Some agents' open request can be answered at once. The others' is in the pane.
            let read = await parts.read(query)
            guard case .allowing = phase else { return }
            if case .choice(let choice) = read { ask(choice) } else { phase = .allowed(note: nil) }
        }
    }

    // MARK: Answering

    /// The sheet came all the way up, or what it shows moved.
    func cameUp() {
        isUp = true
        moved()
    }

    func moved() { still = isUp ? parts.now() : nil }

    var takesTouches: Bool { still.map { parts.now() - $0 >= Self.stillness } ?? false }

    /// The person decided about the request on the sheet.
    func answer(_ answer: ChoiceAnswer) {
        guard case .asking(let choice) = phase, takesTouches, answer.json(for: choice) != nil else { return }
        send(answer, to: choice)
    }

    func tryAgain() {
        switch phase {
        case .unread: read()
        case .unsent(let choice, let answer): send(answer, to: choice)
        default: break
        }
    }

    private func send(_ answer: ChoiceAnswer, to choice: AgentChoice) {
        phase = .sending(choice)
        work = Task {
            let end = await parts.answer(choice, answer) { !self.isStopped }.checked(parts.stillWaits)
            guard case .sending = phase else { return onLate(end) }
            switch end {
            case .sent: onSent()
            case .answered, .ended, .waits, .unsure, .onlyInPane: over(end)
            case .unreached: phase = .unsent(choice, answer)
            case .notAllowed: askPermission()
            }
        }
    }

    // MARK: The end

    /// The sheet is gone. An answer that is on its way goes on, and `onLate` says how it ended.
    func close() { phase = .closed }

    /// The app locked, or the computer went: what hasn't left stays here.
    func stop() {
        isStopped = true
        close()
    }
}

extension ServerConnection {
    /// Whether a pane's agent waits with a request that its computer's Beacon can have answered from
    /// here, or could once the person allows it. Nothing is asked to tell this.
    func offersAnswer(session: String, block: String) -> Bool {
        guard let access = push?.agentAccess(id), access.choosable != nil, agentStatesKnown, !unreadStates.contains(block),
              let b = blockInfo(session: session, block: block), b.isTerminal, isLocal(b),
              let meta = meta[block], !meta.exited, meta.foreground.map(ProcessNames.isRemoteWrapper) != true,
              let top = meta.topRecord, top.status.state == "blocked", let app = top.status.app else { return false }
        return access.offers(app)
    }
}
