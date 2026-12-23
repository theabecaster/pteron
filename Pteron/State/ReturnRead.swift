import Foundation

/// Whether a computer's state is read again when the app returns to the front. Reading is the
/// rule: it is skipped only when the connection proves that the app missed nothing
/// (docs/architecture.md, Return to the front).
///
/// What proves it: the last full read was whole and was made on the connection that is up now.
/// Rex numbers a connection's events with no gaps, and a gap, a drop or a new sync takes the full
/// read's word away. Then the app must have run all along, so that every event it was sent has
/// been taken, and after the background the connection must have answered a ping.
enum ReturnRead {
    enum Away: Equatable {
        /// Never in the background: Control Center, the app switcher's peek.
        case front
        /// In the background. `suspended`: how long iOS had stopped the app, nil when unknown.
        /// `answered`: the connection has answered the ping of the return.
        case background(suspended: Duration?, answered: Bool)
    }

    enum Verdict: Equatable {
        case read
        /// Nothing speaks for a read but the connection hasn't answered yet: ask again with its pong.
        case askConnection
        case keep
    }

    /// A shorter gap between two ticks of `SuspensionWatch` is a busy main thread or a late
    /// timer, not a suspension.
    static let ran: Duration = .milliseconds(1500)

    /// `connection`: the serial of the connection that is up, nil when none is. `wholeRead`: the
    /// serial of the one the last full read was made on, nil when none holds. `incomplete`: a
    /// part of what shows could not be read, or a read an event asked for isn't in yet.
    static func verdict(connection: Int?, wholeRead: Int?, incomplete: Bool, away: Away) -> Verdict {
        guard let connection, connection == wholeRead, !incomplete else { return .read }
        switch away {
        case .front: return .keep
        case .background(let suspended, let answered):
            guard let suspended, suspended <= ran else { return .read }
            return answered ? .keep : .askConnection
        }
    }
}

/// The longest time the app stood still, from the times of ticks that only come while it runs.
struct SuspensionGauge: Equatable {
    private var last: ContinuousClock.Instant
    private(set) var longest: Duration = .zero

    init(now: ContinuousClock.Instant) { last = now }

    mutating func tick(_ now: ContinuousClock.Instant) {
        longest = max(longest, last.duration(to: now))
        last = now
    }
}

/// Ticks from when the app goes to the background until it returns. iOS says nothing about
/// suspending an app; a suspended one misses its ticks. The clock runs on while the phone sleeps.
@MainActor
final class SuspensionWatch {
    private static let interval: Duration = .milliseconds(500)
    private var gauge: SuspensionGauge?
    private var ticks: Task<Void, Never>?

    /// Again without a return between: what was measured so far stays.
    func began() {
        guard gauge == nil else { return }
        gauge = SuspensionGauge(now: .now)
        ticks?.cancel()
        ticks = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.interval)
                guard !Task.isCancelled else { return }
                self?.gauge?.tick(.now)
            }
        }
    }

    /// The app is back: the longest it stood still, or nil when it was not in the background.
    func ended() -> Duration? {
        ticks?.cancel()
        ticks = nil
        gauge?.tick(.now)
        defer { gauge = nil }
        return gauge?.longest
    }
}
