import Testing
@testable import Pteron

/// When a return to the front reads a computer again, and how a suspension is measured.
struct ReturnReadTests {
    private func verdict(connection: Int? = 3, whole: Int? = 3, failed: Bool = false, _ away: ReturnRead.Away) -> ReturnRead.Verdict {
        ReturnRead.verdict(connection: connection, wholeRead: whole, incomplete: failed, away: away)
    }

    @Test func aGlanceAwayKeepsWhatWasReadOnThisConnection() {
        #expect(verdict(.front) == .keep)
    }

    @Test func anUnsuspendedBackgroundWaitsForTheAnswer() {
        #expect(verdict(.background(suspended: .zero, answered: false)) == .askConnection)
        #expect(verdict(.background(suspended: ReturnRead.ran, answered: true)) == .keep)
    }

    @Test func aSuspensionReadsEvenWhenTheConnectionAnswers() {
        #expect(verdict(.background(suspended: ReturnRead.ran + .milliseconds(1), answered: true)) == .read)
        #expect(verdict(.background(suspended: .seconds(3600), answered: true)) == .read)
        #expect(verdict(.background(suspended: nil, answered: true)) == .read, "not known: in doubt")
    }

    @Test(arguments: [ReturnRead.Away.front, .background(suspended: .zero, answered: false), .background(suspended: .zero, answered: true)])
    func withoutAWholeReadOnThisConnectionItReads(_ away: ReturnRead.Away) {
        #expect(verdict(connection: nil, away) == .read, "no connection")
        #expect(verdict(whole: 2, away) == .read, "read on an earlier connection")
        #expect(verdict(whole: nil, away) == .read, "a sync is due, under way or failed")
        #expect(verdict(connection: nil, whole: nil, away) == .read)
        #expect(verdict(failed: true, away) == .read, "part of it could not be read")
    }

    @Test func theGaugeKeepsTheLongestGap() {
        let start = ContinuousClock.now
        var g = SuspensionGauge(now: start)
        g.tick(start + .milliseconds(500))
        g.tick(start + .milliseconds(1000))
        #expect(g.longest == .milliseconds(500))
        // Suspended for a minute: the late tick comes first, then the return.
        g.tick(start + .seconds(61))
        g.tick(start + .milliseconds(61_100))
        #expect(g.longest == .seconds(60))
    }

    @MainActor @Test func theWatchMeasuresOnlyTheBackground() async throws {
        let w = SuspensionWatch()
        #expect(w.ended() == nil)
        w.began()
        w.began()
        try await Task.sleep(for: .milliseconds(50))
        let stood = try #require(w.ended())
        #expect(stood > .zero)
        #expect(w.ended() == nil)
    }
}
