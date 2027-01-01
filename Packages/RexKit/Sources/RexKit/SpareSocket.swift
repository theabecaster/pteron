import Foundation

/// The data socket that a launch opens before any pane asks for one, so that the first fresh start finds it open.
///
/// A launch's first pane starts once the control connection is welcomed and its session is read, and its socket
/// then takes as many round trips to open as the control socket did. Where a tab is going to open (`isWanted`), one
/// data socket is therefore dialled as soon as the control socket has taken the hello: the computer has answered
/// that socket's upgrade by then, so nothing is dialled toward one that is away.
///
/// It belongs to the attempt that dialled it and ends with it. The server closes a socket that has said nothing for
/// 5 s, so one that nobody takes is closed 4 s after it opened (`EarlySocket.ageLimit`). A stream takes it
/// for a HELLO only, and from that turn on it is the stream's early socket: nothing here can close it any more.
@MainActor
final class SpareSocket {
    /// A tab of this computer opens with the connection that is being made. Taken back, it closes the one held.
    var isWanted = false {
        didSet { if !isWanted { drop() } }
    }
    /// The time. Tests set it.
    var now: @MainActor () -> ContinuousClock.Instant = { .now }
    private var held: OpenedSocket?
    /// How long the one held may take to open, in seconds.
    private var deadline: @MainActor () -> Double = { 0 }
    /// The attempt that has had its dial.
    private var dialled: Int?
    private let clock: any ControlClock

    init(clock: any ControlClock) { self.clock = clock }

    /// Whether `attempt` dials one now. Yes once: whoever asks dials.
    func mayDial(attempt: Int) -> Bool {
        guard isWanted, dialled != attempt else { return false }
        dialled = attempt
        return true
    }

    /// Takes over a socket that opens. `deadline`: how long that may take, asked anew whenever the wait looks.
    func hold(_ socket: any StreamSocket, opensWithin deadline: @escaping @MainActor () -> Double) {
        drop()
        let spare = OpenedSocket(socket, at: now(), fresh: true, isSpare: true)
        spare.listen()
        held = spare
        self.deadline = deadline
        Task { [weak self, weak spare, clock] in
            while let left = self?.timeLeft(of: spare) { await clock.sleep(seconds: left / .seconds(1)) }
        }
    }

    /// How long `spare` is good for at least; nil once it is closed or somebody else's. One that still opens is
    /// looked at again before it could have been open for too long.
    private func timeLeft(of spare: OpenedSocket?) -> Duration? {
        guard let spare, held === spare else { return nil }
        var left = EarlySocket.ageLimit - spare.age(at: now())
        if spare.socket.opened == nil { left = min(left, .seconds(deadline()) - (now() - spare.dialledAt)) }
        if left > .zero, !spare.ended { return left }
        drop()
        return nil
    }

    /// Gives it away, once, if a HELLO can still go on it.
    func take() -> OpenedSocket? {
        guard timeLeft(of: held) != nil else { return nil }
        defer { held = nil }
        return held
    }

    func drop() {
        held?.close()
        held = nil
    }
}
