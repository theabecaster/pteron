/// How long a question to the computer takes, by the round trips of the control socket alone: the hello's, every
/// call's and every ping's. The one measure behind `RexControl.linkIsSlow` and `RexControl.callWidth`.
///
/// A round trip is never measured too short. It is measured too long by whatever stands in its way: a large answer, a
/// busy main thread, a program the server asks. So one short trip proves a fast link, at once, and a link that was
/// fast is slow only once nothing came back quickly for a while.
///
/// Times are seconds on a clock that never goes back (`ControlClock.uptime`).
struct LinkSpeed {
    /// A trip this long is a slow link's. 3G takes 200 ms and more.
    static let slowTrip = 0.15
    /// A trip under this ends a slow verdict. Between the two a verdict stays, so a link at the limit doesn't flicker.
    static let fastTrip = 0.1
    /// A link that was fast is slow after so many trips one after another, over so long, with none under `slowTrip`.
    static let slowTrips = 3
    static let slowSpell = 5.0
    /// An answer this much later than the shortest trip waited behind others.
    static let queued = 0.1
    /// A longer answer says nothing of a trip: it takes its own time on the line.
    static let shortAnswer = 4096

    /// Nil until this route was measured.
    private(set) var isSlow: Bool?
    /// The most calls that were out together when one of them came back with no wait. 0: none since the connection
    /// was made.
    private(set) var together = 0
    private var shortest = Double.infinity
    /// What was sent before this says nothing: it went another way, or over another socket.
    private var since = -Double.infinity
    /// The next trip decides alone.
    private var isNew = true
    /// The slow trips since the last other one: when they began, how many came one after another, and when the last
    /// of those was back.
    private var spell: (began: Double, trips: Int, back: Double)?

    /// A new socket. The route's verdict stays until the first trip over it.
    mutating func connects(at now: Double) { starts(at: now) }

    /// Another route. `kindChanged`: between a costly path and another, which makes the verdict worth nothing.
    mutating func rerouted(at now: Double, kindChanged: Bool) {
        starts(at: now)
        if kindChanged { isSlow = nil }
    }

    private mutating func starts(at now: Double) {
        (since, isNew, spell, shortest, together) = (now, true, nil, .infinity, 0)
    }

    /// Whether a trip that began then tells of this route and this socket.
    func counts(sentAt: Double) -> Bool { sentAt >= since }

    /// A question that left at `sentAt` is answered at `now`. `out`: so many were out as it left, itself included.
    /// `mayBeLong`: its time may be the answer's or a program's, so only a short trip says something.
    mutating func answered(sentAt: Double, at now: Double, out: Int = 1, mayBeLong: Bool = false) {
        guard counts(sentAt: sentAt) else { return }
        let trip = now - sentAt
        shortest = min(shortest, trip)
        if trip <= shortest + Self.queued { together = max(together, out) }
        if trip < Self.slowTrip { spell = nil }
        if trip < Self.fastTrip || isNew && trip < Self.slowTrip {
            (isSlow, isNew) = (false, false)
        } else if trip >= Self.slowTrip, !mayBeLong {
            if isNew { (isSlow, isNew) = (true, false) }
            if spell == nil { spell = (sentAt, 1, now) } else if sentAt >= spell!.back { spell!.trips += 1; spell!.back = now }
            if let spell, spell.trips >= Self.slowTrips, now - spell.began >= Self.slowSpell { isSlow = true }
        }
    }
}
