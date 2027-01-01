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
    /// A tab of this computer opens with the connection that is being made.
    var isWanted = false
    /// The time. Tests set it.
    var now: @MainActor () -> ContinuousClock.Instant = { .now }
    private var held: OpenedSocket?
    private let clock: any ControlClock

    init(clock: any ControlClock) { self.clock = clock }

    /// Takes over a socket that opens. `wait`: how long it may take to open.
    func hold(_ socket: any StreamSocket, opensWithin wait: ProgressWait) {
        drop()
        let clock = clock
        let spare = OpenedSocket(socket, at: now(), isSpare: true, clock: HandshakeClock(socket, fresh: true, within: wait) {
            await clock.sleep(seconds: $0 / .seconds(1))
        })
        spare.listen()
        held = spare
        Task { [weak self, weak spare] in
            while let left = self?.timeLeft(of: spare) { await clock.sleep(seconds: left / .seconds(1)) }
        }
    }

    /// How long `spare` may still wait for a stream; nil once it is closed or somebody else's.
    private func timeLeft(of spare: OpenedSocket?) -> Duration? {
        guard let spare, held === spare else { return nil }
        let left = EarlySocket.ageLimit - spare.age(at: now())
        if left > .zero, !spare.ended { return left }
        drop()
        return nil
    }

    /// Gives it away, once, if a HELLO can still go on it.
    func take() -> OpenedSocket? {
        guard let spare = held else { return nil }
        guard !spare.ended, spare.age(at: now()) < EarlySocket.ageLimit else { drop(); return nil }
        held = nil
        return spare
    }

    func drop() {
        held?.close()
        held = nil
    }
}
