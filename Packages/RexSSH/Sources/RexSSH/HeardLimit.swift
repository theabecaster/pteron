import NIOCore

/// The limit of a step that waits for the computer: its time is up after `Time.step` in which
/// nothing at all came from it. While its bytes come, on whatever channel, the answer is behind
/// them, and the wait starts again, up to `Time.whole` in all. A computer that is off sends no
/// byte, so there it is one plain wait of `step`.
final class HeardLimit: @unchecked Sendable {
    // `@unchecked`: the `var`s are read and written on `loop` only.

    struct Time: Sendable {
        var step: TimeAmount
        var whole: TimeAmount
        /// `step`: the finder's own question to Rex takes up to 3 s. `whole`: a channel's full
        /// window takes 32 s on the slowest link the app is built for.
        static let standard = Time(step: .seconds(8), whole: .seconds(60))
    }

    private let time: Time
    private let loop: any EventLoop
    private let heard: @Sendable () -> UInt64
    private let passed: @Sendable () -> Void
    private var last: UInt64
    private var waited = TimeAmount.zero
    private var next: Scheduled<Void>?

    /// Starts the wait. Called on `loop`, as is `passed`, once, unless `cancel()` came first.
    init(_ time: Time, on loop: any EventLoop, heard: @escaping @Sendable () -> UInt64, passed: @escaping @Sendable () -> Void) {
        loop.assertInEventLoop()
        self.time = time
        self.loop = loop
        self.heard = heard
        self.passed = passed
        last = heard()
        wait()
    }

    func cancel() {
        loop.assertInEventLoop()
        next?.cancel()
        next = nil
    }

    private func wait() {
        let step = min(time.step, time.whole - waited)
        next = loop.scheduleTask(in: step) { [self] in
            next = nil
            waited = waited + step
            let now = heard()
            guard now != last, waited < time.whole else { return passed() }
            last = now
            wait()
        }
    }
}
