import Foundation
import Testing
@testable import Pteron

/// History is compressed once output has stopped for a while, with one timer for any number of
/// batches.
struct IdleWaitTests {
    /// Runs batches at `work` and returns when it was idle, and how many timers were set.
    private func run(_ work: [TimeInterval]) -> (idle: [TimeInterval], timers: Int, most: Int) {
        var w = IdleWait(delay: 0.25)
        var due: [TimeInterval] = [], idle: [TimeInterval] = [], timers = 0, most = 0
        func fire(until end: TimeInterval) {
            while let at = due.min(), at <= end {
                due.removeAll { $0 == at }
                if let left = w.fired(at: at) { due.append(at + left); timers += 1 } else { idle.append(at) }
            }
        }
        for t in work {
            fire(until: t)
            if let wait = w.worked(at: t) { due.append(t + wait); timers += 1 }
            most = max(most, due.count)
        }
        fire(until: .infinity)
        return (idle, timers, most)
    }

    @Test func aBurstSetsOneTimerAtATimeAndEndsOnceAfterItsLastBatch() {
        let burst = (0..<1000).map { Double($0) * 0.001 }
        let r = run(burst)
        #expect(r.most == 1)
        #expect(r.timers <= 6)
        #expect(r.idle.count == 1)
        #expect(abs((r.idle.first ?? 0) - (0.999 + 0.25)) < 0.002, "from the last batch, not the first")
    }

    @Test func workAfterTheIdleTimeIsWaitedForAgain() {
        let r = run([1, 2])
        #expect(r.idle.count == 2)
        #expect(abs((r.idle.last ?? 0) - 2.25) < 0.002)
    }

    @Test func workJustBeforeTheTimerFiresIsNotLost() {
        let r = run([0, 0.2499])
        #expect(r.idle.count == 1)
        #expect(abs((r.idle.first ?? 0) - 0.4999) < 0.002)
    }
}
