import XCTest
@testable import Pteron

/// Which panes are loaded before they are opened (`AheadPolicy`), row by row.
final class AheadPolicyTests: XCTestCase {
    private typealias P = AheadPolicy
    private typealias Pane = AheadPolicy.Pane<String>
    private typealias Plan = AheadPolicy.Plan<String>

    private func pane(_ key: String, _ state: P.State = .absent, tries: Int = 0, snapshot: Int? = nil, memory: Int? = nil) -> Pane {
        Pane(key: key, state: state, tries: tries, snapshot: snapshot, memory: memory)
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

    /// One connection carries everything over SSH, and a pane that is opened needs a channel of it too.
    func testAPaidNetworkAndSSHTakeOneHoweverFast() {
        XCTAssertEqual(P.plan(facts { $0.paid = true }, absent(4)).load, ["1"])
        let ssh = facts { $0.ssh = true }, live = (1...3).map { pane("\($0)", .live) }
        XCTAssertEqual(P.plan(ssh, absent(4)).load, ["1"])
        XCTAssertEqual(P.plan(ssh, live + [pane("4"), pane("5")]).load, ["4"])
        XCTAssertEqual(P.plan(ssh, live + [pane("4", .loading), pane("5")]).load, [])
        XCTAssertEqual(P.plan(ssh, live + [pane("4", .live), pane("5")]).load, [], "four of them stay live")
    }

    func testASlowLinkTakesOneAfterTheOtherTheSmallOnesFirst() {
        let slow = facts { $0.slow = true }
        XCTAssertEqual(P.plan(slow, absent(4)).load, ["1"])
        let known = [pane("long", snapshot: 2_000_000), pane("new"), pane("shell", snapshot: 16_000)]
        XCTAssertEqual(P.plan(slow, known).load, ["shell"])
        XCTAssertEqual(P.plan(slow, Array(known.dropLast())).load, ["long"], "then the likeliest")
        XCTAssertEqual(P.plan(facts(), known).load, ["long", "new", "shell"], "on a fast one the likeliest is first")
        XCTAssertEqual(P.plan(slow, [pane("a", .loading), pane("b")]).load, [])
    }

    // MARK: When nothing runs

    func testWhatForbidsAllOfIt() {
        let reasons: [(String, (inout P.Facts) -> Void)] = [
            ("no connection, or a server without snapshots", { $0.connected = false }),
            ("the background, or locked", { $0.inFront = false }),
            ("Low Power Mode", { $0.lowPower = true }),
            ("a hot phone", { $0.hot = true }),
            ("Low Data Mode", { $0.lowData = true }),
            ("the hour's data is used up", { $0.spent = true }),
        ]
        for (why, change) in reasons {
            let plan = P.plan(facts(change), [pane("new"), pane("loads", .loading), pane("lives", .live), pane("waits", .parked)])
            XCTAssertEqual(plan, Plan(drop: ["loads"], park: ["lives"]), "\(why), and no look is due")
        }
    }

    func testWhatOnlyKeepsLoadsAway() {
        let reasons: [(String, (inout P.Facts) -> Void)] = [
            ("the link is too slow for any", { $0.tooSlow = true }),
            ("the system wanted memory back", { $0.strained = true }),
            ("a pane on screen isn't current on a slow link", { ($0.slow, $0.ready, $0.behind) = (true, false, true) }),
            ("nor over SSH", { ($0.ssh, $0.ready, $0.behind) = (true, false, true) }),
        ]
        for (why, change) in reasons {
            let plan = P.plan(facts(change), [pane("new"), pane("loads", .loading), pane("lives", .live)])
            XCTAssertEqual(plan, Plan(drop: ["loads"]), why)
        }
    }

    func testAFastLinkEndsNoLoadForASwitch() {
        let panes = [pane("new"), pane("loads", .loading)]
        let plan = P.plan(facts { ($0.ready, $0.behind) = (false, true) }, panes)
        XCTAssertEqual(plan, Plan(waits: true), "nothing new before the pane on screen is current")
    }

    /// A full-screen cover, say.
    func testWithNoPaneOnScreenNothingBeginsAndNothingEnds() {
        for slow in [false, true] {
            let plan = P.plan(facts { ($0.slow, $0.ready) = (slow, false) }, [pane("loads", .loading), pane("lives", .live), pane("new")])
            XCTAssertTrue(plan.load.isEmpty && plan.drop.isEmpty && plan.park.isEmpty, "slow \(slow)")
        }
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
        XCTAssertEqual(P.plan(facts { ($0.ssh, $0.settledAt) = (true, 999.5) }, absent(1)).load, [])
        XCTAssertEqual(P.plan(facts { $0.settledAt = 999.5 }, absent(1)).load, ["1"])
    }

    /// A switch after typing cut the loads makes the wait no shorter.
    func testASwitchDoesNotShortenTheWaitAfterTyping() {
        let plan = P.plan(facts { ($0.slow, $0.settledAt, $0.quietUntil) = (true, 998, 1009) }, absent(1))
        XCTAssertEqual(plan, Plan(waits: true, again: 9))
        XCTAssertEqual(P.plan(facts { $0.quietUntil = 1009 }, absent(1)).load, ["1"], "a link that is fast now waits for nothing")
        XCTAssertEqual(P.plan(facts { ($0.ssh, $0.quietUntil) = (true, 1009) }, absent(1)).load, [], "over SSH a key cuts loads too")
    }

    // MARK: Which of them

    func testAPaneThatFailedTwiceIsLeftAlone() {
        XCTAssertEqual(P.plan(facts(), [pane("a", tries: 2), pane("b", tries: 1)]).load, ["b"])
    }

    /// What its computer still has waits for the person. What it has not is loaded anew.
    func testAPaneSetAsideStaysSoUntilItIsOpened() {
        let plan = P.plan(facts(), [pane("a", .parked), pane("b", .stale), pane("c", .stale, tries: 2)])
        XCTAssertEqual(plan, Plan(load: ["b"], drop: ["b"], waits: true))
        XCTAssertEqual(P.plan(facts(), [pane("a", .parked)]), Plan(), "nothing is due for it")
    }

    func testAPaneThatWasOpenedIsNoBusinessOfThis() {
        XCTAssertEqual(P.plan(facts(), [pane("a", .opened)]), Plan())
        XCTAssertEqual(P.plan(facts { $0.inFront = false }, [pane("a", .opened)]), Plan())
    }

    // MARK: Data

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
