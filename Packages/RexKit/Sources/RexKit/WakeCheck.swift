/// The check of a pane's data socket at a return to the front, or as the control connection's pong is late: it says
/// how long a silent socket is kept then. It begins with a ping of its own and ends with the pong, and nothing else
/// that is typed, read or asked of the socket meanwhile begins it anew or ends it (`SocketWatch` has all of that).
///
/// A value without a timer or a clock, as `SocketWatch`.
struct WakeCheck {
    typealias Instant = ContinuousClock.Instant

    /// The last ping from before it. The pong of any later one ends it.
    let after: Int
    /// The bytes the pane's own socket had brought when it was last looked at.
    private var seen: UInt64
    /// The same of a connection that all sockets share, from the beginning of the wait: what came before, with the
    /// control connection's answer, says nothing of the socket.
    private var beside: UInt64 = 0
    /// What is left of the longest time a socket's bytes keep it without its pong. A RESUME then costs one handshake,
    /// and brings nothing twice.
    private var left = SocketWatch.life
    /// The wait that judges it. Nil while the control connection's verdict is still to come.
    private var wait: (from: Instant, until: Instant)?

    init(after: Int, seen: UInt64) { (self.after, self.seen) = (after, seen) }

    var isJudged: Bool { wait != nil }

    /// The socket may be silent for so long from now on.
    mutating func judge(after silence: Duration, _ now: Instant, beside heard: UInt64) {
        (wait, beside) = ((now, now + min(silence, left)), heard)
    }

    /// What to do now. `received`, `beside`: what the socket and a shared connection have brought by now. More than
    /// before earns another `silence`: over a shared connection the pong waits behind what comes for other panes.
    mutating func next(_ now: Instant, received: UInt64, beside heard: UInt64, silence: Duration) -> SocketWatch.Step {
        guard let over = wait else { return .nothing }
        guard now >= over.until else { return .wait(over.until) }
        left -= over.until - over.from
        guard seen != received || beside != heard, left > .zero else { return .drop }
        seen = received
        judge(after: silence, now, beside: heard)
        return .wait(now + min(silence, left))
    }
}
