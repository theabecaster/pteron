import XCTest
@testable import Pteron

/// Which panes are loaded before they are opened (`AheadPolicy`), row by row.
final class AheadPolicyTests: XCTestCase {
    private typealias P = AheadPolicy
    private typealias Pane = AheadPolicy.Pane<String>
    private typealias Plan = AheadPolicy.Plan<String>

    private func pane(_ key: String, _ state: P.State = .absent, tries: Int = 0, busy: Bool = false, snapshot: Int? = nil,
                      memory: Int? = nil) -> Pane {
        Pane(key: key, state: state, tries: tries, busy: busy, snapshot: snapshot, memory: memory)
    }

    private func facts(_ change: (inout P.Facts) -> Void = { _ in }) -> P.Facts {
        var f = P.Facts()
        f.now = 1000
        change(&f)
        return f
    }

    private func absent(_ n: Int) -> [Pane] { (1...n).map { pane("\($0)") } }

    // MARK: How many at once

    func testAFastLinkTakesSixAndTheNextAsOneEnds() {
        XCTAssertEqual(P.plan(facts(), absent(8)).load, ["1", "2", "3", "4", "5", "6"])
        let under = (1...5).map { pane("\($0)", .loading) } + [pane("6", .live), pane("7"), pane("8")]
        XCTAssertEqual(P.plan(facts(), under).load, ["7"])
    }

    func testASlowLinkTakesTwoTheSmallOnesFirst() {
        let slow = facts { $0.slow = true }
        XCTAssertEqual(P.plan(slow, absent(4)).load, ["1", "2"])
        let known = [pane("long", snapshot: 2_000_000), pane("new"), pane("shell", snapshot: 16_000)]
        XCTAssertEqual(P.plan(slow, known).load, ["shell", "long"])
        XCTAssertEqual(P.plan(facts(), known).load, ["long", "new", "shell"], "on a fast one the likeliest is first")
        XCTAssertEqual(P.plan(slow, [pane("a", .loading), pane("b", .loading), pane("c")]).load, [])
    }

    // MARK: When nothing runs

    func testWhatForbidsAllOfIt() {
        let reasons: [(String, (inout P.Facts) -> Void)] = [
            ("no connection, or a server without snapshots", { $0.connected = false }),
            ("the background, or locked", { $0.inFront = false }),
            ("Low Power Mode", { $0.lowPower = true }),
            ("a hot phone", { $0.hot = true }),
            ("Low Data Mode", { $0.lowData = true }),
            ("the hour's data is used up", { ($0.paid, $0.spent) = (true, true) }),
        ]
        for (why, change) in reasons {
            let plan = P.plan(facts(change), [pane("new"), pane("loads", .loading), pane("lives", .live), pane("waits", .parked(goesOn: true))])
            XCTAssertEqual(plan, Plan(drop: ["loads"], park: ["lives"]), why)
        }
        XCTAssertFalse(P.plan(facts { $0.spent = true }, absent(1)).load.isEmpty, "only a paid network has an end")
    }

    func testWhatOnlyKeepsLoadsAway() {
        let reasons: [(String, (inout P.Facts) -> Void)] = [
            ("the link is too slow for any", { $0.tooSlow = true }),
            ("the system wanted memory back", { $0.strained = true }),
            ("the keyboard is up on a slow link", { ($0.slow, $0.writes) = (true, true) }),
            ("a pane on screen isn't current on a slow link", { ($0.slow, $0.shownIsReady) = (true, false) }),
        ]
        for (why, change) in reasons {
            let plan = P.plan(facts(change), [pane("new"), pane("loads", .loading), pane("lives", .live)])
            XCTAssertEqual(plan, Plan(drop: ["loads"]), why)
        }
    }

    func testAFastLinkGoesOnWhilePersonsTypeAndSwitch() {
        let panes = [pane("new"), pane("loads", .loading)]
        XCTAssertEqual(P.plan(facts { $0.writes = true }, panes).load, ["new"])
        XCTAssertEqual(P.plan(facts { $0.shownIsReady = false }, panes), Plan(), "nothing new before the pane on screen is current")
    }

    // MARK: When it begins

    func testItWaitsASecondAfterATouchOrAKey() {
        for slow in [false, true] {
            let plan = P.plan(facts { ($0.slow, $0.usedAt) = (slow, 999.6) }, absent(1))
            XCTAssertEqual(plan.load, [])
            XCTAssertEqual(plan.again ?? 0, 0.6, accuracy: 0.001)
        }
        XCTAssertEqual(P.plan(facts { $0.usedAt = 999 }, absent(1)).load, ["1"])
    }

    func testOnASlowLinkTheTabThePersonWentToHasASecondToo() {
        XCTAssertEqual(P.plan(facts { ($0.slow, $0.settledAt) = (true, 999.5) }, absent(1)).load, [])
        XCTAssertEqual(P.plan(facts { $0.settledAt = 999.5 }, absent(1)).load, ["1"])
    }

    /// A switch after typing cut the loads makes the wait no shorter.
    func testASwitchDoesNotShortenTheWaitAfterTyping() {
        let plan = P.plan(facts { ($0.slow, $0.settledAt, $0.quietUntil) = (true, 998, 1009) }, absent(1))
        XCTAssertEqual(plan, Plan(again: 9))
        XCTAssertEqual(P.plan(facts { $0.quietUntil = 1009 }, absent(1)).load, ["1"], "a link that is fast now waits for nothing")
    }

    // MARK: Which of them

    func testAPaneThatFailedTwiceIsLeftAlone() {
        XCTAssertEqual(P.plan(facts(), [pane("a", tries: 2), pane("b", tries: 1)]).load, ["b"])
    }

    func testAPaneSetAsideGoesOnWhereItsComputerStillHasItAndElseBeginsAnew() {
        let plan = P.plan(facts(), [pane("a", .parked(goesOn: true)), pane("b", .parked(goesOn: false)), pane("c", .parked(goesOn: false), tries: 2)])
        XCTAssertEqual(plan, Plan(load: ["b"], resume: ["a"], drop: ["b"], again: P.Limits.judged))
        XCTAssertEqual(P.plan(facts { $0.shownIsReady = false }, [pane("a", .parked(goesOn: true))]), Plan(), "the pane on screen comes first")
    }

    func testAPaneThatWasOpenedIsNoBusinessOfThis() {
        XCTAssertEqual(P.plan(facts(), [pane("a", .opened)]), Plan())
        XCTAssertEqual(P.plan(facts { $0.inFront = false }, [pane("a", .opened)]), Plan())
    }

    // MARK: Data

    func testOnAPaidNetworkOneBusyPaneStaysLive() {
        let panes = [pane("a", .live, busy: true), pane("b", .live), pane("c", .live, busy: true), pane("d", .parked(goesOn: true), busy: true)]
        let paid = P.plan(facts { $0.paid = true }, panes)
        XCTAssertEqual(paid, Plan(park: ["c"]), "the likeliest of them, and a parked one stays so")
        XCTAssertEqual(P.plan(facts { ($0.paid, $0.othersBusy) = (true, true) }, panes).park, ["a", "c"])
        XCTAssertEqual(P.plan(facts(), panes).park, [])
    }

    func testTheMeterCountsTheLastHour() {
        var meter = SlidingMeter()
        meter.add(4 << 20, at: 0)
        meter.add(3 << 20, at: 1800)
        XCTAssertEqual(meter.total(at: 3599), 7 << 20)
        XCTAssertEqual(meter.total(at: 3661), 3 << 20)
        XCTAssertEqual(meter.total(at: 7300), 0)
        // Twelve panes that each stay under the busy limit: 43 MB an hour if nothing ended them.
        var quiet = SlidingMeter(), at = 0.0
        while quiet.total(at: at) < P.Limits.paid { at += 1; quiet.add(12 * 1000, at: at) }
        XCTAssertLessThan(at, 15 * 60)
        for minute in 0..<500 { quiet.add(1, at: at + Double(minute) * 60) }
        XCTAssertEqual(quiet.total(at: at + 499 * 60), 61)
    }

    // MARK: Memory

    func testALoadNeedsRoom() {
        XCTAssertEqual(P.plan(facts { $0.places = 1 }, absent(3)).load, ["1"])
        XCTAssertEqual(P.plan(facts { $0.bytes = 20 << 20 }, absent(3)).load, ["1", "2"], "8 MB each while nobody knows their size")
        let known = [pane("huge", snapshot: 9 << 20, memory: 30 << 20), pane("small", snapshot: 9000, memory: 1 << 20)]
        XCTAssertEqual(P.plan(facts { $0.bytes = 20 << 20 }, known).load, ["small"])
    }

    func testAtMostTwoLargeSnapshotsAtOnce() {
        let large = 5 << 20
        let panes = [pane("a", .loading, snapshot: large)] + ["b", "c"].map { pane($0, snapshot: large, memory: large) } + [pane("d")]
        XCTAssertEqual(P.plan(facts(), panes).load, ["b", "d"])
    }

    // MARK: The order

    func testTheOrder() {
        let tabs = ["a", "b", "c", "d", "e", "f"]
        XCTAssertEqual(P.order(tabs, shown: "c", agents: ["f"], recent: ["c", "a", "gone"]), ["f", "a", "b", "d", "e"])
        XCTAssertEqual(P.order(tabs, shown: nil, agents: [], recent: []), tabs)
    }
}
