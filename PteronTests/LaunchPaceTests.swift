import Foundation
import Testing
@testable import Pteron

/// The launch transition's clock and what is drawn by it.
@MainActor
struct LaunchPaceTests {
    private static let hole = LaunchHole(start: StickerPeelTimeline.flightStart, duration: LaunchSplashView.metalIris, clear: 14)
    private static let times = stride(from: -0.3, through: 2, by: 0.001)
    /// Before the peel, as it begins, in the middle of it, as the hole begins to open, and while it opens.
    nonisolated private static let moments = [-0.2, 0, 0.005, 0.1, 0.35, 0.6, 0.7, 1.0, 1.4]

    private func pace(_ at: Double) -> LaunchPace {
        var p = LaunchPace()
        p.hurry(at: at)
        return p
    }

    @Test func withNothingLiveThePositionIsTheTime() {
        let p = LaunchPace()
        for t in Self.times { #expect(p.position(at: t) == t && p.time(of: t) == t) }
    }

    @Test(arguments: moments) func nothingJumpsWhenThePaneIsLive(_ at: Double) {
        let p = pace(at)
        for t in Self.times where t <= max(at, 0) { #expect(p.position(at: t) == t) }
        for t in Self.times {
            let step = p.position(at: t + 0.001) - p.position(at: t)
            #expect(step > 0.00099 && step < 0.001 * LaunchPace.quick + 1e-6, "\(t): \(step)")
            #expect(abs(p.time(of: p.position(at: t)) - t) < 1e-9, "\(t)")
        }
    }

    /// In the middle of the peel the pace itself doesn't jump either.
    @Test func aChangeUnderWayEasesIn() {
        let p = pace(0.35)
        func speed(_ t: Double) -> Double { (p.position(at: t + 1e-5) - p.position(at: t)) / 1e-5 }
        #expect(abs(speed(0.351) - 1) < 0.02)
        #expect(abs(speed(0.35 + LaunchPace.ease) - LaunchPace.quick) < 0.02)
    }

    @Test(arguments: moments) func itNeverEndsLater(_ at: Double) {
        let p = pace(at)
        for position in [Self.hole.start, Self.hole.end, Self.hole.settled] { #expect(p.time(of: position) <= position) }
    }

    @Test func aPaneThatIsLiveBeforeThePeelHasTheHoleOpenInThreeQuartersOfASecond() {
        for p in [pace(-0.2), pace(0)] {
            #expect(p.time(of: Self.hole.start) >= 0.30 && p.time(of: Self.hole.start) < 0.35)
            #expect(p.time(of: Self.hole.end) < 0.76)
        }
    }

    @Test func onlyTheFirstCounts() {
        var p = pace(0.2)
        let first = p
        p.hurry(at: 0.1)
        p.hurry(at: 0.9)
        #expect(p == first)
    }

    // MARK: The hole

    @Test func theHoleGrowsFromTheArtToTheWholeScreen() {
        let h = Self.hole
        for t in [-1, 0, h.start] { #expect(h.scale(at: t) == 1 && h.cover(at: t) == 1 && h.zoom(at: t) == 1.2) }
        #expect(abs(h.scale(at: h.end) - 14) < 1e-9 && abs(h.cover(at: h.end)) < 1e-9)
        #expect(abs(h.scale(at: h.start + h.duration / 2) - 14.0.squareRoot()) < 1e-9)
        #expect(h.cover(at: h.start + h.duration * 0.85) == 1)
        #expect(h.zoom(at: h.settled) == 1 && h.zoom(at: h.settled - 0.001) < 1.0002)
    }

    @Test func theDepthIsThereForThePeelAndGoesAsTheHoleOpens() {
        let h = Self.hole
        #expect(h.depth(at: -0.1) == 0 && h.depth(at: 0) == 0)
        #expect(h.depth(at: 0.05) == 1 && h.depth(at: h.start) > 0.999)
        #expect(h.depth(at: h.start + h.duration * 0.45) < 0.001 && h.depth(at: h.end) < 0.001)
    }
}
