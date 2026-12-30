/// How long a ping of the control connection waits for its pong: until the computer was silent
/// for the deadline, or a cap is reached. Pure; `RexControl.ping` sleeps and says what came.
struct PongWait {
    enum Kind {
        /// Over a connection that all sockets share (`RexTransport.heard`).
        case shared
        /// Over sockets with a connection each: the keepalive, the watchdog, a change of route.
        case ordinary
        /// The same, at the return to the foreground.
        case atReturn
    }

    let kind: Kind
    private let deadline: Double
    private let policy: ReconnectPolicy
    private var cap: Double
    private var waited = 0.0
    private var quiet = 0.0

    init(_ kind: Kind, deadline: Double, policy: ReconnectPolicy) {
        self.kind = kind
        self.deadline = deadline
        self.policy = policy
        cap = switch kind {
        case .shared: policy.pongDeadlineHeard
        case .ordinary: policy.pongDeadlineElsewhere
        case .atReturn: policy.wakePongDeadlineHeard
        }
    }

    /// The seconds to the next look, nil when the wait is over. `longCall`: a call that can answer
    /// at length is out. Its reply shows no byte before it is whole, so more silence is allowed.
    /// The longer cap then stays for this ping, or the reply's own arrival would end the wait
    /// with the pong right behind it.
    mutating func next(longCall: Bool) -> Double? {
        var allowed = deadline
        if longCall, kind == .ordinary {
            allowed = max(deadline, policy.pongDeadlineLongCall)
            cap = max(cap, policy.pongDeadlineHeard)
        }
        let left = min(allowed - quiet, cap - waited)
        // Under a millisecond is now, as in `ReconnectPolicy.untilFloor`.
        guard left > 0.001 else { return nil }
        switch kind {
        case .shared: return left
        // One look falls on the deadline itself, for `isLate`.
        case .ordinary: return min(policy.pongLook, left, isLate ? left : deadline - waited)
        case .atReturn: return min(waited == 0 ? policy.wakeUnheard : policy.pongLook, left)
        }
    }

    /// An ordinary ping without its pong for the whole deadline. If it goes on, the panes must show
    /// for themselves that they are current.
    var isLate: Bool { kind == .ordinary && waited >= deadline }

    /// `seconds` passed, and something came in them or not. True when that renewed the wait. Before
    /// the first look of a return only a pong counts (`RexTransport.pongsElsewhere`): a dead
    /// socket can still hold messages from before the app was suspended.
    mutating func looked(after seconds: Double, heard: Bool, pong: Bool = false) -> Bool {
        let counts = kind == .atReturn && waited == 0 ? pong : heard
        waited += seconds
        quiet = counts ? 0 : quiet + seconds
        return counts
    }
}
