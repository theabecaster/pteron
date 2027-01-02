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
    /// A trip under this ends a slow verdict. Between the two it takes `inARow`, so a link at the limit doesn't flicker.
    static let fastTrip = 0.1
    /// So many trips one after another, all on one side of `slowTrip`, turn a verdict.
    static let inARow = 3
    /// The slow ones take this long at least, with no longer gap between two of them.
    static let slowSpell = 5.0
    /// A window's reads whose trips differ by more than this waited behind each other.
    static let queued = 0.1
    /// A longer answer takes its own time on the line, and the time of those right behind it.
    static let shortAnswer = 4096

    /// Nil until this route was measured.
    private(set) var isSlow: Bool?
    /// How many of the gate's reads the link takes at once, as far as it has shown.
    private(set) var width: Int
    private let least: Int, most: Int
    /// The gate's reads that are out, by request, and those of them that have yet to come back for the width to
    /// double: all that were out as it was full.
    private var reads: Set<String> = [], window: Set<String> = []
    /// The window's shortest and longest trip so far.
    private var shortest = Double.infinity, longest = 0.0
    /// A window waited. On a full link each read then leaves as another is back, and their trips are alike however long
    /// they wait, so the next window begins only once all of them are back.
    private var isFull = false
    /// What was sent before this says nothing: it went another way, over another socket, or before the app was away.
    private var since = -Double.infinity
    /// When the last large answer was in.
    private var largeCame = -Double.infinity
    /// The next trip decides alone.
    private var isNew = true
    /// The last trips, one after another and all on one side of `slowTrip`: when they began, how many they are, and
    /// when the last was back.
    private var row: (slow: Bool, began: Double, trips: Int, back: Double)?
    /// The shortest trip on this route, of this socket, since the app was last away. Nil until there was one that was
    /// nobody else's time.
    private(set) var shortestTrip: Double?
    /// What was sent before this may have gone another way, so its trip is no shortest one.
    private var doubtedAt = -Double.infinity

    /// `least`: the width until the link has shown more. `most`: the widest it gets.
    init(least: Int = ReconnectPolicy.standard.syncCalls, most: Int = ReconnectPolicy.standard.syncCallsMost) {
        (self.least, self.most, width) = (least, most, least)
    }

    /// A new socket, whose first trip decides. The route's verdict stays until then.
    mutating func connects(at now: Double) {
        forget(at: now)
        isNew = true
    }

    /// Another route, whose first trip decides. Until then a verdict stays only between two that cost nothing: what was
    /// fast on one cellular route is not known to be on the next, and Wi-Fi and cellular say nothing of each other.
    mutating func rerouted(at now: Double, costly: Bool, kindChanged: Bool) {
        connects(at: now)
        if costly || kindChanged { isSlow = nil }
    }

    /// This may be another route by now: no trip from before is the shortest here. The verdict stays until that is sure.
    mutating func doubted(at now: Double) { (shortestTrip, doubtedAt) = (nil, now) }

    /// The app leaves the front, or is back: the time between is no trip, and the phone may be in another place. Wi-Fi
    /// keeps its verdict as if nothing had been, cellular has to show again that it is fast.
    mutating func away(at now: Double, costly: Bool) {
        forget(at: now)
        if costly, isSlow == false { (isSlow, isNew) = (nil, true) }
    }

    private mutating func forget(at now: Double) {
        (since, row, shortestTrip) = (now, nil, nil)
        startNarrow()
    }

    /// What is out now tells nothing of the width.
    private mutating func startNarrow() { (width, reads, window, isFull) = (least, [], [], false) }

    /// A read of the gate leaves, as request `id`.
    mutating func leaves(_ id: String) {
        if reads.isEmpty { isFull = false }
        reads.insert(id)
        if !isFull, window.isEmpty, reads.count >= width { (window, shortest, longest) = (reads, .infinity, 0) }
    }

    /// A question that left at `sentAt` is answered at `now`, with `bytes`; `read`: one the gate let through, by its
    /// request. `mayBeLong`: its time may be a program's or another answer's, so only a short trip says something.
    mutating func answered(sentAt: Double, at now: Double, bytes: Int = 0, mayBeLong: Bool = false, read: String? = nil) {
        guard sentAt >= since else { return }
        if bytes >= Self.shortAnswer { largeCame = now }
        let trip = max(0, now - sentAt), mayBeLong = mayBeLong || sentAt < largeCame
        if sentAt >= doubtedAt, shortestTrip.map({ trip < $0 }) ?? !(mayBeLong || bytes >= Self.shortAnswer) { shortestTrip = trip }
        if let read { cameBack(read, after: trip, mayBeLong: mayBeLong) }
        judge(trip, from: sentAt, to: now, mayBeLong: mayBeLong)
    }

    /// The width doubles once a whole window is back and none of it waited, and halves as soon as one did. A window with
    /// an answer whose time may be another's is thrown away.
    private mutating func cameBack(_ read: String, after trip: Double, mayBeLong: Bool) {
        reads.remove(read)
        guard window.remove(read) != nil else { return }
        if mayBeLong { return window = [] }
        (shortest, longest) = (min(shortest, trip), max(longest, trip))
        if longest > shortest + Self.queued {
            (width, window, isFull) = (max(least, width / 2), [], true)
        } else if window.isEmpty {
            width = min(most, 2 * width)
        }
    }

    private mutating func judge(_ trip: Double, from sentAt: Double, to now: Double, mayBeLong: Bool) {
        let slow = trip >= Self.slowTrip
        if slow, mayBeLong { return }
        if let last = row, last.slow == slow, !slow || sentAt - last.back <= Self.slowSpell {
            // One that was out together with the last of them is no trip of its own.
            if sentAt >= last.back { row = (slow, last.began, last.trips + 1, now) }
        } else {
            row = (slow, sentAt, 1, now)
        }
        let turns = row.map { $0.trips >= Self.inARow && (!slow || $0.back - $0.began >= Self.slowSpell) } ?? false
        guard isNew || trip < Self.fastTrip || turns else { return }
        if slow, isSlow == false { startNarrow() }
        (isSlow, isNew) = (slow, false)
    }
}
