/// A deadline for an answer that may be behind other bytes of the connection it shares: when it
/// ends and bytes came meanwhile (`RexTransport.heard`), it starts again, up to `cap` in all.
/// Where sockets share no connection `heard` stays 0, and it is one plain wait.
struct ProgressWait: Sendable, ExpressibleByIntegerLiteral {
    /// Asked whenever the wait looks: a deadline that grew meanwhile holds from where the wait began.
    let seconds: @MainActor @Sendable () -> Double
    let cap: Double
    let heard: @MainActor @Sendable () -> UInt64

    init(seconds: @escaping @MainActor @Sendable () -> Double, cap: Double, heard: @escaping @MainActor @Sendable () -> UInt64) {
        self.seconds = seconds
        self.cap = cap
        self.heard = heard
    }

    init(seconds: Double, cap: Double, heard: @escaping @MainActor @Sendable () -> UInt64) {
        self.init(seconds: { seconds }, cap: cap, heard: heard)
    }

    /// A wait that nothing renews.
    init(seconds: Double) { self.init(seconds: seconds, cap: seconds) { 0 } }
    init(integerLiteral seconds: Int) { self.init(seconds: Double(seconds)) }

    /// Returns when the wait is over, or when the task is cancelled; the caller checks which.
    @MainActor
    func run(_ sleep: @MainActor (Double) async -> Void) async {
        var last = heard(), began = 0.0, waited = 0.0
        while true {
            let left = min(began + seconds(), cap) - waited
            if left > 0.001 {
                await sleep(left)
                guard !Task.isCancelled else { return }
                waited += left
            } else {
                let now = heard()
                guard now != last, cap - waited > 0.001 else { return }
                last = now
                began = waited
            }
        }
    }
}
