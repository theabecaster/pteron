import Foundation

/// A terminal data socket to the sample (`rex.data.terminal.v1`), with no network under it.
///
/// It answers a HELLO with a ticket from `data.connect` with a WELCOME that keeps nothing for a
/// RESUME (its window is 0), then the pane's size; from then on the pane's output as plain
/// bytes. A RESUME is refused (REJECT 0x03), and so is an unknown ticket (0x01). A socket for
/// any other subprotocol has no ticket, so its HELLO is refused too.
@MainActor
final class SampleDataSocket: StreamSocket {
    private weak var world: SampleWorld?
    private var inbox: [Result<Data?, Error>] = []
    private var waiter: CheckedContinuation<Data?, Error>?
    private var pongs = HeldPongs()
    private var handshaken = false
    private(set) var closed = false
    private(set) var closeCode = 0
    private(set) var pane: SamplePane?
    private(set) var clientID: String?
    /// Marks this stream's own messages (`APCFilter`).
    private(set) var nonce: UInt64 = 0

    init(world: SampleWorld) { self.world = world }

    // MARK: StreamSocket

    func send(_ data: Data) async throws {
        guard !closed else { throw URLError(.networkConnectionLost) }
        // Only the handshake is read: input goes over the control connection.
        guard !handshaken else { return }
        handshaken = true
        let b = [UInt8](data)
        switch b.first {
        case 0x01 where b.count == 17:
            guard let world, let r = world.redeem(ticket: Array(b[1...])) else { return refuse(0x01) }
            welcome(pane: r.pane, client: r.client)
        case 0x02:
            // Nothing is kept for a RESUME: the stream starts afresh with a ticket.
            refuse(0x03)
        default:
            refuse(0x01)
        }
    }

    func receive() async throws -> Data? {
        pongs.asked()
        if !inbox.isEmpty {
            let next = inbox.removeFirst()
            pongs.took(next)
            return try next.get()
        }
        if closed { throw URLError(.networkConnectionLost) }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func close() { end() }
    func abort() { end() }

    func ping() async throws {
        if closed { throw URLError(.networkConnectionLost) }
    }

    func pingBehindMessages() async throws {
        try await ping()
        guard waiter == nil else { return }
        try await withCheckedThrowingContinuation { pongs.hold($0, behind: inbox.count) }
    }

    // MARK: The sample's side

    /// Output of the pane.
    func deliver(_ bytes: [UInt8]) { push(.success(Data(bytes))) }

    /// One of Rex's messages, in this stream's nonce.
    func message(_ m: JSONObject) {
        push(.success(Data(("\u{1b}_rex1;\(nonce);" + JSONCodec.encode(m) + "\u{1b}\\").utf8)))
    }

    /// The sample ends the stream with `code`: what was sent before it is still read, then the
    /// socket fails with that close status.
    func serverClose(code: Int) {
        guard !closed else { return }
        closed = true
        let was = pane
        pane = nil
        push(.failure(URLError(.networkConnectionLost)), code: code)
        world?.socketClosed(self, pane: was)
    }

    private func welcome(pane: SamplePane, client: String) {
        nonce = UInt64.random(in: 1...UInt64.max)
        var w: [UInt8] = [0x81]
        w += (0..<16).map { _ in UInt8.random(in: 0...255) }
        // Three reserved bytes, then the resume window: 0 ms, nothing is kept.
        w += [0, 0, 0] + [0, 0, 0, 0]
        for k in 0..<8 { w.append(UInt8((nonce >> (8 * UInt64(k))) & 0xff)) }
        self.pane = pane
        clientID = client
        push(.success(Data(w)))
        world?.socketOpened(self, pane: pane)
    }

    private func refuse(_ reason: UInt8) {
        push(.success(Data([0x82, reason])))
        closed = true
    }

    private func push(_ r: Result<Data?, Error>, code: Int? = nil) {
        if let w = waiter {
            waiter = nil
            if let code { closeCode = code }
            w.resume(with: r)
        } else {
            inbox.append(r)
            if let code { closeCode = code }
        }
    }

    /// Closed from this side (`close`, `abort`): a waiting read ends, nothing more arrives.
    private func end() {
        let wasOpen = !closed, was = pane
        closed = true
        inbox = []
        pongs.fail(URLError(.cancelled))
        pane = nil
        if let w = waiter {
            waiter = nil
            w.resume(throwing: URLError(.cancelled))
        }
        if wasOpen { world?.socketClosed(self, pane: was) }
    }
}
