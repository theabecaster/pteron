import XCTest
@testable import RexKit

/// What follows from what is known of a pane's socket, and from its check at a return, without a stream, a socket or a
/// clock.
final class SocketWatchTests: XCTestCase {
    private typealias Limits = SocketWatch.Limits

    /// Everything that can happen to a watch.
    private enum Event: String, CaseIterable {
        case leaves, answered, lost, bytes, pong, oldPong, beside, route, pause, read, away, back, wake, late, reconnected, verdict
    }

    /// A watch and a return's check, whoever does what they say, and what must be true of that whatever happens.
    private struct Bench {
        /// The silence a return's check allows, and the moment behind the control connection's word.
        static let wake = Duration.milliseconds(2500), grace = Duration.milliseconds(500)
        var watch = SocketWatch()
        private var check: WakeCheck?
        private var received: UInt64 = 0
        var now = ContinuousClock.now
        var limits = Limits(patience: .seconds(20), typed: .seconds(20), history: nil)
        var beside: UInt64 = 0
        /// The control connection's, where it has one of this route.
        var trip: Duration?
        private(set) var isFenced = false
        private(set) var isDropped = false
        /// The pings that left and have no pong, with the time and the answers there were.
        private(set) var pings: [(number: Int, left: ContinuousClock.Instant, answers: Int)] = []
        private(set) var pingsSent = 0
        private(set) var steps: [String] = []
        private(set) var textsOut = 0
        private var answers = 0, paused = false, wordIsDue = false
        private(set) var away = false
        private(set) var wrong: [String] = []
        /// The first ping since the socket last showed that it lives, if it was typed at by then.
        private var typedSince: ContinuousClock.Instant?
        let start: ContinuousClock.Instant

        init() { start = now }

        var time: Double { (now - start) / .seconds(1) }

        func limits(typed: Double) -> Limits {
            Limits(patience: limits.patience, typed: .seconds(typed), history: limits.history)
        }

        /// Does what the watch says now. Returns the time at which it wants to be asked again.
        @discardableResult
        mutating func look() -> ContinuousClock.Instant? {
            for _ in 0..<10 where !isDropped {
                switch watch.next(now, check == nil ? limits : nil, beside: beside) {
                case .nothing: return looksAtCheck(nil)
                case .wait(let until):
                    if until <= now { wrong.append("waits for a time that has passed") }
                    return looksAtCheck(until)
                case .ping:
                    if paused || away { wrong.append("a ping while paused: \(paused), away: \(away)") }
                    pings.append((watch.pinged(now), now, answers))
                    pingsSent += 1
                    steps.append("ping \(Int(time.rounded()))")
                    if typedSince == nil, watch.isTyped { typedSince = now }
                case .fence:
                    isFenced = true
                    steps.append("fence \(Int(time.rounded()))")
                case .drop:
                    if paused || away { wrong.append("a drop while paused: \(paused), away: \(away)") }
                    if let typedSince, watch.isTyped, now - typedSince < limits.patience { wrong.append("typed text had \(now - typedSince)") }
                    isDropped = true
                    steps.append("drop \(Int(time.rounded()))")
                }
            }
            if !isDropped { wrong.append("never done") }
            return nil
        }

        private mutating func looksAtCheck(_ next: ContinuousClock.Instant?) -> ContinuousClock.Instant? {
            guard !paused, let step = check?.next(now, received: received, beside: beside, silence: Self.wake) else { return next }
            if case .wait(let until) = step {
                if until <= now { wrong.append("checks at a time that has passed") }
                return min(next ?? until, until)
            }
            guard step == .drop else { return next }
            if away { wrong.append("a drop while away") }
            isDropped = true
            steps.append("drop \(Int(time.rounded()))")
            return nil
        }

        mutating func pass(_ seconds: Double) {
            let end = now + .seconds(seconds)
            while let next = look(), next <= end, !isDropped { now = next }
            now = end
            look()
        }

        mutating func pong(oldest: Bool) {
            guard let ping = oldest ? pings.first : pings.last, !away else { return }
            pings.removeAll { $0.number <= ping.number }
            if let check, ping.number > check.after { self.check = nil }
            let reason = watch.ponged(ping.number, now, isWhole: limits.history == nil, trip: trip)
            // One from before the watch began anew says nothing.
            if watch.lastSign == now { typedSince = pings.isEmpty ? nil : now }
            guard reason != nil else { return }
            if textsOut > 0 { wrong.append("lowered with text out") }
            if ping.answers < answers { wrong.append("lowered by a ping from before the answer") }
            isFenced = false
        }

        mutating func ask(_ reason: SocketWatch.Reason) {
            isFenced = true
            watch.ask(reason, now)
        }

        private mutating func begins() {
            check = WakeCheck(after: watch.sent, seen: received)
            if !wordIsDue { check?.judge(after: Self.wake, now, beside: beside) }
            ask(.wake)
        }

        mutating func fails(_ number: Int) {
            XCTAssertTrue(pings.contains { $0.number == number })
            watch.failed(until: now + Self.grace)
            check = nil
        }

        mutating func happens(_ event: Event, wordIsDue due: Bool = false) {
            wordIsDue = due
            switch event {
            case .leaves:
                // Nothing typed leaves past a fence.
                guard !isFenced else { break }
                textsOut += 1
                watch.textLeft()
            case .answered, .lost:
                guard textsOut > 0 else { break }
                textsOut -= 1
                if event == .answered { answers += 1 }
                watch.textEnded(delivered: event == .answered, now)
            case .bytes:
                watch.came(now)
                received += 1
                typedSince = nil
            case .pong: pong(oldest: false)
            case .oldPong: pong(oldest: true)
            case .beside: beside += 1
            case .route: watch.routeChanged()
            case .pause:
                paused = true
                watch.pause()
            case .read:
                if paused {
                    typedSince = typedSince.map { _ in now }
                    if check?.isJudged == true { check?.judge(after: Self.wake, now, beside: beside) }
                }
                paused = false
                watch.goOn(now)
            case .away:
                (away, typedSince, check) = (true, nil, nil)
                pings = []
                watch.wentAway()
            case .back:
                away = false
                watch.cameBack(now)
            case .wake:
                (away, typedSince) = (false, nil)
                watch.cameBack(now)
                begins()
            // Neither comes in the background.
            case .late: if !away, check == nil { if watch.isTyped { ask(.wake) } else { begins() } }
            case .reconnected: if !away { ask(.reconnect) }
            case .verdict: if check?.isJudged == false { check?.judge(after: Self.grace, now, beside: beside) }
            }
            look()
        }
    }

    private func bench(_ events: Event..., after: Double = 0) -> Bench {
        var b = Bench()
        for e in events { b.happens(e) }
        b.pass(after)
        return b
    }

    // MARK: One after the other

    /// Typed text, then one more thing a second after its answer, and nothing ever again: what is done, and when.
    func testWhatFollowsTypedTextAndOneMoreThing() {
        let table: [(Event, [String])] = [
            (.leaves, ["ping 3", "fence 6", "drop 23"]),
            (.bytes, []),
            (.beside, ["ping 3", "fence 6", "ping 6", "drop 23"]),
            (.route, ["ping 3", "fence 6", "ping 6", "drop 23"]),
            (.pause, []),
            (.read, ["ping 3", "fence 6", "ping 6", "drop 23"]),
            (.away, []),
            (.back, ["ping 3", "fence 6", "ping 6", "drop 23"]),
            (.wake, ["ping 1", "drop 4"]),
            (.late, ["ping 1", "drop 21"]),
            (.reconnected, ["ping 1", "drop 21"]),
        ]
        for (event, steps) in table {
            var b = bench(.leaves, .answered)
            b.pass(1)
            b.happens(event)
            b.pass(100)
            XCTAssertEqual(b.steps, steps, event.rawValue)
            XCTAssertEqual(b.wrong, [], event.rawValue)
        }
    }

    /// The same a second after its first ping left, four seconds after the answer.
    func testWhatFollowsAnOpenPingAndOneMoreThing() {
        let table: [(Event, [String])] = [
            // No ping can answer for text that is out.
            (.leaves, ["ping 3", "fence 6", "drop 23"]),
            (.bytes, ["ping 3"]),
            (.pong, ["ping 3"]),
            (.pause, ["ping 3"]),
            (.read, ["ping 3", "fence 6", "ping 6", "drop 23"]),
            (.away, ["ping 3"]),
            (.wake, ["ping 3", "ping 4", "drop 7"]),
            (.late, ["ping 3", "ping 4", "drop 23"]),
            (.reconnected, ["ping 3", "ping 4", "drop 23"]),
        ]
        for (event, steps) in table {
            var b = bench(.leaves, .answered)
            b.pass(4)
            b.happens(event)
            b.pass(100)
            XCTAssertEqual(b.steps, steps, event.rawValue)
            XCTAssertEqual(b.wrong, [], event.rawValue)
        }
    }

    /// The control connection's pong is late while a question is open: another ping, and only typed text keeps its time.
    func testALatePongAsksAnOpenQuestionAfresh() {
        var b = bench(.leaves, .answered, after: 7)
        b.happens(.late)
        b.pass(100)
        XCTAssertEqual(b.steps, ["ping 3", "fence 6", "ping 6", "ping 7", "drop 23"])
        b = bench(.reconnected, after: 1)
        b.happens(.late)
        b.pass(100)
        XCTAssertEqual(b.steps, ["ping 0", "ping 1", "drop 4"])
    }

    /// A socket nobody typed at keeps the times it always had.
    func testAQuestionOnItsOwnHasTheTimeOfItsReason() {
        for (event, drop) in [(Event.wake, 2.5), (.late, 2.5), (.reconnected, 20)] {
            var b = bench(event)
            b.pass(drop - 0.1)
            XCTAssertFalse(b.isDropped, event.rawValue)
            b.pass(0.2)
            XCTAssertTrue(b.isDropped, event.rawValue)
        }
    }

    // MARK: Whatever happens

    /// Every three things that can happen, at every pace, before typed text and behind it. What must never be done is
    /// checked by the bench; and once all is calm, a socket that says nothing is found.
    func testNoThreeThingsInARowBreakTheRules() {
        var runs = 0
        for first in Event.allCases {
            for second in Event.allCases {
                for third in Event.allCases {
                    for pace in [0.1, 2, 4] {
                        for typesLast in [false, true] {
                            var b = Bench()
                            let what = "\(first), \(second), \(third), \(pace) s apart, typed last: \(typesLast)"
                            if !typesLast { for e in [Event.leaves, .answered] { b.happens(e) } }
                            for e in [first, second, third] {
                                b.pass(pace)
                                b.happens(e)
                            }
                            // Calm: whoever was away is back, and what is out is answered.
                            b.happens(.verdict)
                            if b.away { b.happens(.back) }
                            if b.watch.isPaused { b.happens(.read) }
                            while b.textsOut > 0 { b.happens(.answered) }
                            if typesLast, !b.isFenced { for e in [Event.leaves, .answered] { b.happens(e) } }
                            let isWatched = b.watch.isOpen
                            if typesLast { XCTAssertTrue(isWatched || b.isDropped, what) }
                            // A pong that took 12 s says that the way is that long: six such trips, twice.
                            b.pass(200)
                            XCTAssertEqual(b.isDropped, isWatched || b.isDropped, what)
                            XCTAssertEqual(b.wrong, [], what)
                            runs += 1
                            guard b.wrong.isEmpty, b.isDropped == (isWatched || b.isDropped) else { return }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(runs, 16 * 16 * 16 * 6)
    }

    /// The same, and then the socket answers every ping: the fence comes down, and nothing is dropped.
    func testASocketThatAnswersIsNeverDropped() {
        for first in Event.allCases {
            for second in Event.allCases {
                for third in Event.allCases {
                    var b = Bench()
                    for e in [Event.leaves, .answered, first, second, third] {
                        b.happens(e)
                        b.pass(0.3)
                        if !b.watch.isPaused { b.happens(.oldPong) }
                    }
                    b.happens(.verdict)
                    if b.away { b.happens(.back) }
                    if b.watch.isPaused { b.happens(.read) }
                    while b.textsOut > 0 { b.happens(.answered) }
                    for _ in 0..<200 {
                        b.pass(0.2)
                        b.happens(.oldPong)
                    }
                    let what = "\(first), \(second), \(third)"
                    XCTAssertFalse(b.isDropped, what)
                    XCTAssertFalse(b.isFenced, what)
                    XCTAssertFalse(b.watch.isOpen, what)
                    XCTAssertEqual(b.wrong, [], what)
                }
            }
        }
    }

    // MARK: Output and its pong

    /// A socket delivers in order: where one ping has no pong, a second one gets none sooner.
    func testWhileItsBytesComeATypedSocketIsKeptAndNotAskedAgain() {
        var b = bench(.leaves, .answered, after: 6)
        XCTAssertTrue(b.isFenced)
        for _ in 0..<60 {
            b.pass(2)
            b.happens(.bytes)
        }
        XCTAssertFalse(b.isDropped)
        XCTAssertEqual(b.pingsSent, 2, "the text's, and its fence's")
        b.happens(.pong)
        if b.isFenced { b.happens(.pong) }
        XCTAssertFalse(b.isFenced)
        XCTAssertEqual(b.wrong, [])
    }

    /// However many pings have no pong yet.
    func testEachQuestionIsAskedAtOnce() {
        var b = bench(.leaves, .answered, after: 6)
        for _ in 0..<60 {
            b.pass(2)
            b.happens(.bytes)
        }
        for event in [Event.reconnected, .wake, .reconnected, .reconnected, .wake] {
            let sent = b.pingsSent
            b.happens(event)
            XCTAssertEqual(b.pingsSent, sent + 1, event.rawValue)
        }
        b.happens(.pong)
        XCTAssertFalse(b.isFenced)
        XCTAssertEqual(b.wrong, [])
    }

    /// Also where a ping and a key are out.
    func testAReturnIsAskedAtOnceWithAKeyOut() {
        var b = bench(.leaves, .answered, after: 4)
        b.happens(.leaves)
        XCTAssertEqual(b.pingsSent, 1)
        b.happens(.wake)
        XCTAssertEqual(b.pingsSent, 2)
        b.happens(.pong)
        XCTAssertTrue(b.isFenced, "the key may still change the screen")
        b.happens(.answered)
        XCTAssertEqual(b.pingsSent, 3)
        b.happens(.pong)
        XCTAssertFalse(b.isFenced)
        XCTAssertEqual(b.wrong, [])
    }

    /// Only the bytes keep it: once they stop it has its patience, and no more.
    func testATypedSocketWhoseBytesStopIsDropped() {
        var b = bench(.leaves, .answered, after: 7)
        for _ in 0..<20 {
            b.pass(2)
            b.happens(.bytes)
        }
        b.pass(41)
        XCTAssertTrue(b.isDropped)
    }

    /// Panes that begin to load share the link with what is on its way already. What they gave stays as they are done.
    func testMorePanesGiveTypedTextMoreTimeFromItsPingOn() {
        var b = bench(.leaves, .answered, after: 10)
        b.limits = b.limits(typed: 40)
        b.pass(20)
        b.limits = b.limits(typed: 20)
        b.pass(12.9)
        XCTAssertFalse(b.isDropped)
        b.pass(0.2)
        XCTAssertTrue(b.isDropped)
    }

    func testAMinuteIsTheMostForASocketNobodyTypedAt() {
        var b = bench(.reconnected)
        while b.time < 59.9 {
            b.pass(1)
            b.happens(.bytes)
            XCTAssertEqual(b.isDropped, b.time >= 60)
        }
        b.pass(1)
        XCTAssertTrue(b.isDropped)
    }

    /// An old pong with output in front of it asks again, twice at most.
    func testAnOldPongBehindOutputIsAskedForTwiceMore() {
        var b = bench(.reconnected)
        for turn in 1...3 {
            XCTAssertTrue(b.isFenced)
            XCTAssertEqual(b.pingsSent, turn)
            b.happens(.bytes)
            b.pass(1)
            b.happens(.pong)
        }
        XCTAssertFalse(b.isFenced)
    }

    // MARK: A history, and the background

    /// A new socket has no round trip of its own: the control connection's says what a first pong behind output may take.
    func testAFirstPongIsHeldToTheControlConnectionsTrip() {
        // The trip, when the pong comes, and whether it counts. A short trip makes the 300 ms no shorter.
        let cases: [(trip: Double?, after: Double, counts: Bool)] = [(0.46, 0.6, true), (0.46, 0.62, false), (0.02, 0.29, true), (0.02, 0.31, false),
                                                                     (nil, 0.29, true), (nil, 0.31, false)]
        for (trip, after, counts) in cases {
            var b = Bench()
            b.trip = trip.map { .seconds($0) }
            b.ask(.stream)
            b.look()
            b.happens(.bytes)
            b.pass(after)
            b.pong(oldest: false)
            XCTAssertEqual(!b.isFenced, counts, "\(trip ?? 0) \(after)")
        }
    }

    /// Its own trip is the better measure, longer or shorter.
    func testASocketsOwnTripComesFirst() {
        for (own, after, counts) in [(0.1, 0.5, false), (0.8, 0.9, true)] {
            var b = Bench()
            b.trip = .seconds(0.46)
            b.ask(.stream)
            b.look()
            b.pass(own)
            b.pong(oldest: false)
            XCTAssertFalse(b.isFenced)
            b.ask(.wake)
            b.look()
            b.happens(.bytes)
            b.pass(after)
            b.pong(oldest: false)
            XCTAssertEqual(!b.isFenced, counts, "\(own)")
        }
    }

    func testAHistoryIsDroppedForItsOwnSilenceOnly() {
        var b = Bench()
        b.limits = Limits(patience: .seconds(20), typed: .seconds(20), history: .seconds(30))
        b.happens(.bytes)
        for event in [Event.bytes, .beside] {
            b.pass(29)
            b.happens(event)
        }
        b.pass(29)
        XCTAssertFalse(b.isDropped)
        b.pass(1.1)
        XCTAssertTrue(b.isDropped)
        XCTAssertEqual(b.pingsSent, 0)
    }

    /// How long after this moment the socket is dropped.
    private func dropsAfter(_ b: inout Bench) -> Double {
        let from = b.time
        while !b.isDropped, b.time - from < 100 { b.pass(0.1) }
        XCTAssertEqual(b.wrong, [])
        return b.time - from
    }

    /// Typed at or not, its ping out or not, away for a moment or for long, with a word of the control connection to
    /// wait for or not.
    func testAReturnDropsADeadSocketAsSoonWhateverWasTyped() {
        for typed in [0.0, 1, 4, 7] {
            for away in [1.0, 60] {
                for (due, drops) in [(true, 0.5), (false, 2.5)] {
                    var b = Bench()
                    if typed > 0 { for e in [Event.leaves, .answered] { b.happens(e) } }
                    b.pass(typed)
                    b.happens(.away)
                    b.pass(away)
                    b.happens(.wake, wordIsDue: due)
                    if due { b.happens(.verdict) }
                    XCTAssertEqual(dropsAfter(&b), drops, accuracy: 0.15, "typed \(typed) s before, away for \(away) s, due: \(due)")
                }
            }
        }
    }

    /// The control connection's word can be here before the pane is.
    func testAReturnBehindTheWordDropsATypedSocketAsSoonAsAnyOther() {
        for typed in [0.0, 1, 4, 7] {
            var b = Bench()
            if typed > 0 { for e in [Event.leaves, .answered] { b.happens(e) } }
            b.pass(typed)
            for e in [Event.away, .verdict, .back, .wake] { b.happens(e) }
            XCTAssertEqual(dropsAfter(&b), 2.5, accuracy: 0.15, "typed \(typed) s before")
        }
    }

    /// A shared connection's bytes may be what the pong waits behind, but for those up to the control connection's word.
    func testASharedConnectionsBytesCountFromTheWordOn() {
        for count in 0..<4 {
            var b = bench(.beside)
            b.happens(.wake, wordIsDue: true)
            b.happens(.beside)
            b.happens(.verdict)
            for _ in 0..<count {
                b.pass(0.4)
                b.happens(.beside)
            }
            let left = [0.5, 2.6, 4.7, 4.3][count]
            XCTAssertEqual(dropsAfter(&b), left, accuracy: 0.15, "\(count) times")
        }
    }

    /// Nothing but bytes and its pong changes what a return allows.
    func testNothingElseChangesAReturnsTime() {
        for event in [Event.leaves, .answered, .lost, .route, .late, .reconnected, .verdict] {
            for due in [true, false] {
                var b = bench(.leaves)
                b.happens(.wake, wordIsDue: due)
                if due { b.happens(.verdict) }
                b.pass(0.2)
                b.happens(event)
                XCTAssertEqual(dropsAfter(&b), due ? 0.3 : 2.3, accuracy: 0.15, "\(event.rawValue), due: \(due)")
            }
        }
    }

    /// A message in the moment after the word is progress, and worth as much as at any return.
    func testAMessageBehindTheWordGivesATypedSocketAReturnsTime() {
        for typed in [0.0, 1, 4, 7] {
            var b = Bench()
            if typed > 0 { for e in [Event.leaves, .answered] { b.happens(e) } }
            b.pass(typed)
            b.happens(.away)
            b.pass(60)
            b.happens(.wake, wordIsDue: true)
            b.happens(.verdict)
            b.happens(.bytes)
            XCTAssertEqual(dropsAfter(&b), 3, accuracy: 0.15, "typed \(typed) s before")
        }
    }

    /// So is one before the word: what is under way behind it can take longer than the moment.
    func testAMessageBeforeTheWordCountsToo() {
        var b = Bench()
        b.happens(.wake, wordIsDue: true)
        b.pass(0.2)
        b.happens(.bytes)
        b.pass(0.2)
        b.happens(.verdict)
        XCTAssertEqual(dropsAfter(&b), 3, accuracy: 0.15)
    }

    func testAFailedPingEndsTheSocketWhateverComes() {
        for event in [Event.bytes, .pause, .reconnected, .wake] {
            var b = bench(.wake)
            b.fails(1)
            b.happens(event)
            b.pass(0.4)
            XCTAssertFalse(b.isDropped, event.rawValue)
            b.pass(0.2)
            XCTAssertTrue(b.isDropped, event.rawValue)
        }
    }
    /// The next one was out already, and its pong on its way.
    func testNoPongCountsAndNoPingLeavesOnceOneFailed() {
        var b = bench(.wake, .reconnected)
        b.fails(1)
        XCTAssertFalse(b.watch.leaves(2))
        b = bench(.wake, .reconnected)
        b.fails(1)
        b.happens(.pong)
        XCTAssertTrue(b.isFenced)
        b.pass(0.6)
        XCTAssertTrue(b.isDropped)
    }
}
