import Foundation

/// What the pane knows on the main thread when a key is typed, that the grid cannot say: whether
/// this is a place where a typed character may be guessed at all.
public struct EchoHostConditions: Equatable, Sendable {
    /// The catch-up fence is up: the screen may be behind the program.
    public var fenced = false
    /// The keyboard is composing (IME marked text).
    public var composing = false
    /// A selection is up.
    public var selecting = false
    /// Find is open.
    public var finding = false
    /// The view is scrolled into the history.
    public var scrolledBack = false
    /// The agent that runs in the pane (`BlockMeta.agentKind`).
    public var agent: AgentKind?
    /// That agent is the program the keys go to.
    public var agentInFront = false
    /// The program in front, as the server names it; nil when unknown.
    public var foreground: String?

    public init(fenced: Bool = false, composing: Bool = false, selecting: Bool = false, finding: Bool = false,
                scrolledBack: Bool = false, agent: AgentKind? = nil, agentInFront: Bool = false, foreground: String? = nil) {
        self.fenced = fenced
        self.composing = composing
        self.selecting = selecting
        self.finding = finding
        self.scrolledBack = scrolledBack
        self.agent = agent
        self.agentInFront = agentInFront
        self.foreground = foreground
    }

    /// Where a key typed now may be a guess: at the prompt of a shell in front (or of `ssh`, whose
    /// remote shell must then mark its prompt) with no agent, or in the field of an agent in
    /// front whose field is known. Nil with anything of the pane's own in the way, and for an
    /// unknown foreground.
    public var place: EchoPlace? {
        guard !fenced, !composing, !selecting, !finding, !scrolledBack else { return nil }
        if let agent { return agentInFront && EchoFieldProgram.isKnown(agent) ? .field(agent) : nil }
        return EchoForeground.allows(foreground) ? .prompt : nil
    }
}

/// The pane's main-thread gate for predicted echo: a key typed where no guess may be made
/// reaches the predictor as a boundary, so it ends the epoch like any other input that is not a
/// plain key. Boundaries pass as they are. Several characters in one write are a guess only in an
/// agent's field.
public enum EchoHostGate {
    public static func admit(_ kind: EchoInputKind, at place: EchoPlace?) -> EchoInputKind {
        switch kind {
        case .boundary, .focus: return kind
        case .char, .backspace: return place != nil ? kind : .boundary(newLine: false)
        case .edit:
            if case .field = place { return kind }
            return .boundary(newLine: false)
        }
    }
}
