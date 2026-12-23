import Foundation

/// Waits until nothing has happened for `delay`, with one timer: work that comes while the timer
/// runs only moves the time it is waiting for. Seconds on any clock that doesn't run backwards.
struct IdleWait {
    let delay: TimeInterval
    private var last: TimeInterval = 0
    private var running = false

    init(delay: TimeInterval) { self.delay = delay }

    /// Work ended. Returns how long to set the timer for, nil when one runs already.
    mutating func worked(at now: TimeInterval) -> TimeInterval? {
        last = now
        guard !running else { return nil }
        running = true
        return delay
    }

    /// The timer fired. Returns how long to set it for again, nil when it has been idle long enough.
    mutating func fired(at now: TimeInterval) -> TimeInterval? {
        let left = last + delay - now
        // A timer's own rounding is no reason for one more.
        if left > 0.001 { return left }
        running = false
        return nil
    }
}
