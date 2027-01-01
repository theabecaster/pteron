import Foundation

/// The clock of the launch transition (docs/architecture.md, The opening). The sticker and the hole are both
/// drawn for a position in the choreography, in seconds: 1 to 1 with the time since its start, until the pane
/// under the splash is live. From then on the rest runs `quick` times as fast, all of it together, so it is the
/// same opening and only a shorter one. The change eases in, and no position is ever skipped.
struct LaunchPace: Sendable, Equatable {
    static let quick = 1.9
    /// How long the change takes. None for an opening that is quick from its first frame.
    static let ease = 0.12

    /// When the change begins. Nil: never.
    private(set) var hurried: Double?

    private static let gain = quick - 1
    private var ramp: Double { (hurried ?? 0) > 0 ? Self.ease : 0 }

    /// Only the first counts.
    mutating func hurry(at time: Double) {
        if hurried == nil { hurried = max(time, 0) }
    }

    func position(at time: Double) -> Double {
        guard let hurried, time > hurried else { return time }
        let since = time - hurried
        return time + Self.gain * (since < ramp ? since * since / (2 * ramp) : since - ramp / 2)
    }

    /// When the choreography gets to `position`.
    func time(of position: Double) -> Double {
        guard let hurried, position > hurried else { return position }
        let ahead = position - hurried, eased = ramp + Self.gain * ramp / 2
        let since = ahead < eased ? ramp / Self.gain * ((1 + 2 * Self.gain * ahead / ramp).squareRoot() - 1)
            : (ahead + Self.gain * ramp / 2) / Self.quick
        return hurried + since
    }
}

/// The hole the launch art leaves, and the app behind it, by the position in the choreography.
struct LaunchHole: Sendable, Equatable {
    /// When the hole begins to open, and how long it takes at the plain pace.
    let start: Double
    let duration: Double
    /// How large it is when it has cleared the screen (`LaunchClearing`).
    let clear: Double

    /// When its depth is all there.
    static let deep = 0.05

    var end: Double { start + duration }
    /// The hole's bitmap is soft at a large scale; by then its edge is leaving the screen, so the last bit fades.
    var fades: Double { start + duration * 0.85 }
    /// Nothing of the hole's depth is left.
    var lifted: Double { start + duration * 0.45 }
    /// The app has come to rest.
    var settled: Double { start + duration * 1.5 }

    private func opened(_ position: Double) -> Double { min(max((position - start) / duration, 0), 1) }

    /// Zooming reads as constant speed when the scale moves evenly in log space, so the exponent is eased
    /// (smoothstep): the hole opens gently, rushes through the screen's edges, then lands.
    func scale(at position: Double) -> Double {
        let u = opened(position)
        return exp(log(clear) * u * u * (3 - 2 * u))
    }

    /// The hole's depth: in as the sticker starts to lift, there for the whole peel, then lifting while the hole
    /// opens, so the app comes up into the light and nothing of it is left by the time the edge is large and soft.
    func depth(at position: Double) -> Double {
        let gone = min(max((position - start) / (lifted - start), 0), 1)
        return min(max(position / Self.deep, 0), 1) * (1 - StickerPeelTimeline.cubicBezier(0.42, 0, 1, 1, gone))
    }

    /// The app behind it settles from 1.2 to its size: a spring without bounce.
    func zoom(at position: Double) -> Double {
        guard position < settled else { return 1 }
        let x = 2 * Double.pi * max(position - start, 0) / duration
        return 1 + 0.2 * (1 + x) * exp(-x)
    }
}
