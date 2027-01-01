import Foundation
import os

/// Time as `RexControl` reads it: the retry backoff, the welcome and wake deadlines and the
/// keepalive. `SystemControlClock` is the real one; tests pass a clock they move by hand, so a
/// backoff of 15 s is checked without waiting for it.
@MainActor
protocol ControlClock: AnyObject, Sendable {
    var now: Date { get }
    /// Seconds on a clock that never goes back and doesn't stop while the phone sleeps, for a round trip: read where
    /// a socket calls back, before the main actor has its turn.
    nonisolated var uptime: Double { get }
    /// Returns after `seconds`, or at once when the task is cancelled; the caller checks which.
    func sleep(seconds: Double) async
    /// Calls `body` every `interval` seconds until the returned timer is cancelled.
    func every(_ interval: TimeInterval, _ body: @escaping @MainActor () -> Void) -> any ControlTimer
}

/// A repeating timer of a `ControlClock`.
@MainActor
protocol ControlTimer: AnyObject {
    func cancel()
}

/// The system's time: `Task.sleep` and a `Timer` on the main run loop.
@MainActor
final class SystemControlClock: ControlClock {
    var now: Date { Date() }

    nonisolated var uptime: Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    func sleep(seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    func every(_ interval: TimeInterval, _ body: @escaping @MainActor () -> Void) -> any ControlTimer {
        RunLoopTimer(Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            Task { @MainActor in body() }
        })
    }

    private final class RunLoopTimer: ControlTimer {
        private let timer: Timer
        init(_ timer: Timer) { self.timer = timer }
        func cancel() { timer.invalidate() }
    }
}

/// When something happened, told from whatever queue it happened on.
final class Moment: Sendable {
    private let time = OSAllocatedUnfairLock<Double?>(initialState: nil)
    var at: Double? { time.withLock { $0 } }
    func came(at now: Double) { time.withLock { $0 = now } }
}

/// What a socket's send ends with when the message was on its way and nobody can know how far it
/// came. It must not be sent again: a line and its Return could run twice. Any other error of a
/// send says that the message never left.
public struct SendFateUnknown: Error {
    public let reason: any Error
    public init(_ reason: any Error) { self.reason = reason }
}

/// What `RexControl` needs of its WebSocket. The requirements are `URLSessionWebSocketTask`'s own
/// methods, so the real socket is that task as it is; tests pass a socket whose every callback
/// they call themselves, in any order and at any time.
public protocol ControlSocket: PongSending, Sendable {
    var maximumMessageSize: Int { get set }
    var state: URLSessionTask.State { get }
    /// The answer to the upgrade request, once there is one.
    var response: URLResponse? { get }
    var closeCode: URLSessionWebSocketTask.CloseCode { get }
    var closeReason: Data? { get }

    func resume()
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable ((any Error)?) -> Void)
    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void)
    /// Drops the connection with no close frame.
    func cancel()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension URLSessionWebSocketTask: ControlSocket {}
