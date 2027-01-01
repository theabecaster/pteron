import Foundation

/// A terminal's data socket that is open, or opens, and has sent no HELLO or RESUME yet, with its deadline.
@MainActor
final class OpenedSocket {
    let socket: any StreamSocket
    let dialledAt: ContinuousClock.Instant
    /// It opened beside the hello of its control connection, before there was a stream for it (`SpareSocket`).
    let isSpare: Bool
    private(set) var clock: HandshakeClock
    /// An early socket listens from the start, so that it knows when the server ends it:
    /// its first message, or its failure. After the HELLO that message is the answer.
    private(set) var first: Task<Result<Data?, Error>, Never>?
    /// The first message came. Before a HELLO it can only be the socket's end.
    private var answered = false
    private var closed = false
    /// No HELLO can go on it any more.
    var ended: Bool { answered || closed || clock.expired }

    init(_ socket: any StreamSocket, at: ContinuousClock.Instant, isSpare: Bool = false, clock: HandshakeClock) {
        self.socket = socket
        self.isSpare = isSpare
        self.clock = clock
        dialledAt = at
    }

    /// What `EarlySocket.ageLimit` is for. The server counts from the upgrade. So does a spare one, whose dial may
    /// take long and has a deadline of its own; any other counts from its dial, which is the safe side.
    func age(at now: ContinuousClock.Instant) -> Duration {
        isSpare ? socket.opened.map { now - $0 } ?? .zero : now - dialledAt
    }

    func listen() {
        let socket = self.socket
        first = Task { [weak self] in
            let r: Result<Data?, Error>
            do { r = .success(try await socket.receive()) } catch { r = .failure(error) }
            self?.answered = true
            return r
        }
    }

    /// A stream takes a spare socket: the dial's deadline ends and the one of the stream's handshake begins.
    func handOver(to clock: HandshakeClock) {
        self.clock.leave()
        self.clock = clock
    }

    func close() {
        guard !closed, !clock.expired else { return }
        closed = true
        clock.leave()
        socket.close()
    }
}
