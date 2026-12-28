import Foundation

/// Whether Deny or Allow Once on a notification may answer. The phone's signature covers the request's id
/// and the answer, not the words the person read, and those came through the push gateway. So Beacon is asked for
/// the request first, over the encrypted connection, and nothing is sent unless its own text is what the
/// notification showed. Anything else is for the sheet, which shows Beacon's text. Pure.
enum ChoiceNotice: Equatable {
    case answer(AgentChoice, decision: String)
    /// Nothing is sent, and the notification says this.
    case sheet(ChoiceEnd)

    /// The body Beacon gives the notification of a request, built as `Choice::notice` does (Relay/src/agents/choice.rs).
    static func body(of choice: AgentChoice) -> String {
        ([choice.title] + choice.details.map(\.text)).joined(separator: "\n")
    }

    /// `shown`: the notification's body, exactly as it came. Whether there is still time is asked as
    /// the answer leaves (`ChoiceAnswers.answer`, `mayLeave`).
    init(_ role: AgentChoice.Decision.Role, shown: String, read: ChoiceRead) {
        switch read {
        case .choice(let choice):
            // By their bytes: Swift calls texts equal that are written with other characters.
            guard choice.whole, let decision = choice.only(role), Self.body(of: choice).utf8.elementsEqual(shown.utf8) else {
                self = .sheet(.onlyInPane)
                return
            }
            self = .answer(choice, decision: decision.id)
        case .none: self = .sheet(.ended)
        case .onlyInPane: self = .sheet(.onlyInPane)
        case .notAllowed: self = .sheet(.notAllowed)
        case .unreached: self = .sheet(.unreached)
        }
    }
}
