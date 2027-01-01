import Foundation
@testable import RexKit

/// A `RexTransport` over a `WeakLink` to a `WeakRexServer`.
@MainActor
final class WeakTransport: RexTransport {
    enum Kind {
        /// As `URLSessionTransport`: every WebSocket has a TCP connection of its own.
        case sockets
        /// As RexSSH's `SSHTransport`: every WebSocket is a channel of the control socket's connection.
        case channels
    }

    let kind: Kind
    let link: WeakLink
    let server: WeakRexServer
    /// Every socket asked for, in order.
    private(set) var controls: [WeakSocket] = []
    private(set) var panes: [WeakSocket] = []

    /// The requests and answers, in bytes, that open a socket, one round trip each.
    typealias Trips = [(up: Int, down: Int)]
    /// TCP, TLS 1.3 with its certificates, the upgrade.
    private static let socketTrips: Trips = [(60, 60), (500, 3500), (400, 200)]
    /// TCP, versions and algorithms, keys, the service, the key's offer, its proof.
    private static let linkTrips: Trips = [(60, 60), (1200, 1200), (100, 800), (60, 60), (200, 100), (700, 60)]
    /// The channel, the upgrade.
    private static let channelTrips: Trips = [(100, 60), (400, 200)]

    init(_ kind: Kind, link: WeakLink, server: WeakRexServer) {
        self.kind = kind
        self.link = link
        self.server = server
    }

    /// As the two real ones: SSH counts what its connection reads, URLSession's stays 0.
    var heard: UInt64 { kind == .channels ? controls.last?.flow.down.heard ?? 0 : 0 }
    /// What came whole on data sockets that have a connection of their own: it says that the path
    /// lives, and nothing of `heard`.
    fileprivate(set) var dataMessages: UInt64 = 0
    fileprivate(set) var dataPongs: UInt64 = 0
    /// Those of the pongs that came soon after their ping (`ReconnectPolicy.freshPong`).
    fileprivate(set) var freshPongs: UInt64 = 0

    var heardElsewhere: UInt64 { dataMessages + dataPongs }
    var pongsElsewhere: UInt64 { freshPongs }

    func controlSocket() -> any ControlSocket {
        // A new attempt has a new SSH connection, and ends the one before.
        if kind == .channels { controls.last?.linkEnds() }
        let trips = kind == .sockets ? Self.socketTrips : Self.linkTrips + Self.channelTrips
        let s = WeakSocket(self, WeakFlow(link), trips: trips, isControl: true)
        controls.append(s)
        return WeakControlSocket(s)
    }

    func dataSocket(_ subprotocol: String) -> any StreamSocket {
        let s = kind == .sockets ? WeakSocket(self, WeakFlow(link), trips: Self.socketTrips, isControl: false)
            : WeakSocket(self, controls.last!.flow, trips: Self.channelTrips, isControl: false)
        panes.append(s)
        s.open()
        return s
    }

    func tunnelSession(handshakeDeadline: @escaping @MainActor @Sendable () -> Double,
                       gate: @escaping @MainActor @Sendable () -> Bool) -> TunnelSession? { nil }
    func finish(closing: (any ControlSocket)?) {}
}

/// Both ends of one WebSocket: the client's calls, and what the server does with it.
@MainActor
final class WeakSocket: StreamSocket {
    /// What a client's end tells the server.
    enum End: Equatable {
        /// A close frame, with a status or without one.
        case frame(Int?)
        /// The connection is gone, with no close frame.
        case lost
    }

    private enum Phase { case new, opening, open, ended(any Error) }
    private enum Item {
        case message(Data), pong(Int), close(Int)
        var bytes: Int { if case .message(let d) = self { d.count } else { 0 } }
    }

    /// What a channel may have under way or unread, and what its client reads ahead.
    static let window = 256 * 1024

    let transport: WeakTransport
    let flow: WeakFlow
    let isControl: Bool
    private let trips: WeakTransport.Trips
    private var link: WeakLink { transport.link }
    private var shares: Bool { transport.kind == .channels }

    private var phase = Phase.new
    /// What waits for the socket to open: true sends it, false says that it never left.
    private var unsent: [(Bool) -> Void] = []
    private var inbox: [Item] = []
    private var receivers: [(Result<Data, any Error>) -> Void] = []
    private var pongs: [Int: (Error?) -> Void] = [:]
    /// The pings whose pong waits until every message before it was used (`pingBehindMessages`).
    private var behind: Set<Int> = []
    /// The server answers no ping on this socket from now on.
    var ignoresPings = false
    private(set) var closeCode = 0
    /// When the open socket took its first message.
    private(set) var firstLeft: ContinuousClock.Instant?

    let askedAt: Double
    /// When this end gave the socket up or heard of its end.
    private(set) var endedAt: Double?
    /// Each time this end gave it up.
    private(set) var ends: [End] = []
    /// Each ping: when it left, and when its pong came.
    private(set) var pings: [(sent: Double, pong: Double?)] = []

    init(_ transport: WeakTransport, _ flow: WeakFlow, trips: WeakTransport.Trips, isControl: Bool) {
        self.transport = transport
        self.flow = flow
        self.trips = trips
        self.isControl = isControl
        askedAt = transport.link.time
    }

    var isOver: Bool { endedAt != nil }

    // MARK: The client's end

    func open() {
        guard case .new = phase else { return }
        phase = .opening
        trip(0)
    }

    private func trip(_ i: Int) {
        flow.up.send(trips[i].up) { [self] in
            // The last one is the upgrade: the server has the socket from here.
            if i == trips.count - 1 { transport.server.opened(self) }
            down(trips[i].down) { [self] in
                guard case .opening = phase else { return }
                if i + 1 < trips.count { return trip(i + 1) }
                phase = .open
                let waiting = unsent
                unsent = []
                for go in waiting { go(true) }
            }
        }
    }

    /// `done` hears that the socket took the message, or why not.
    func send(_ data: Data, done: @escaping (Error?) -> Void) {
        let go = { [self] (open: Bool) in
            guard open else { return done(URLError(.cancelled)) }
            if firstLeft == nil { firstLeft = link.instant }
            flow.up.send(data.count) { [self] in transport.server.received(data, on: self) }
            done(nil)
        }
        switch phase {
        case .new, .opening: unsent.append(go)
        case .open: go(true)
        case .ended(let e): done(e)
        }
    }

    func receive(_ done: @escaping (Result<Data, any Error>) -> Void) {
        receivers.append(done)
        hand()
    }

    func ping(behindMessages: Bool = false, _ done: @escaping (Error?) -> Void) {
        if case .ended(let e) = phase { return done(e) }
        let n = pings.count
        if behindMessages { behind.insert(n) }
        pings.append((link.time, nil))
        pongs[n] = done
        let go = { [self] (open: Bool) in
            if open { flow.up.send(6) { [self] in if !ignoresPings { push(.pong(n), bytes: 6) } } }
        }
        if case .open = phase { go(true) } else { unsent.append(go) }
    }

    /// This end gives the socket up.
    func end(_ how: End) {
        ends.append(how)
        guard !isOver else { return }
        over(URLError(.cancelled))
        if shares, isControl {
            // The close frame, if there is one, is the last thing on the connection.
            flow.up.send(10) { [self] in
                transport.server.ended(self, how)
                for p in transport.panes where p.flow === flow { transport.server.ended(p, .lost) }
                flow.down.drop()
            }
            linkEnds()
        } else {
            flow.up.send(10) { [self] in
                outbox = []
                if !shares { flow.down.drop() }
                transport.server.ended(self, how)
            }
        }
    }

    /// The connection under this control socket's channels closes: they all end here.
    fileprivate func linkEnds() {
        if !isOver { return end(.lost) }
        for p in transport.panes where p.flow === flow { p.over(URLError(.networkConnectionLost)) }
    }

    private func over(_ why: any Error) {
        guard !isOver else { return }
        endedAt = link.time
        phase = .ended(why)
        inbox = []
        let r = receivers, p = pongs.sorted { $0.key < $1.key }, waiting = unsent
        unsent = []
        receivers = []
        pongs = [:]
        for done in r { done(.failure(why)) }
        for (_, done) in p { done(why) }
        for go in waiting { go(false) }
    }

    private func arrived(_ item: Item) {
        guard !isOver else { return }
        // A channel's frames are read as they come, unless the ping asked for its turn. URLSession
        // reads no pong while a message that nobody asked for is ahead of it.
        if shares, case .pong(let n) = item, !behind.contains(n) { return pong(n) }
        if !shares, !isControl {
            if case .message = item { transport.dataMessages += 1 }
            if case .pong(let n) = item {
                transport.dataPongs += 1
                if link.time - pings[n].sent <= ReconnectPolicy.freshPong { transport.freshPongs += 1 }
            }
        }
        inbox.append(item)
        hand()
    }

    private func hand() {
        if case .ended(let e) = phase {
            let r = receivers
            receivers = []
            for done in r { done(.failure(e)) }
            return
        }
        while let first = inbox.first {
            switch first {
            case .pong(let n):
                // A channel's waits until the message before it was used: the next one is asked for.
                guard !shares || !receivers.isEmpty else { return }
                inbox.removeFirst()
                pong(n)
            case .message(let d):
                guard !receivers.isEmpty else { return }
                inbox.removeFirst()
                refill()
                receivers.removeFirst()(.success(d))
            case .close(let code):
                closeCode = code
                return over(URLError(.networkConnectionLost))
            }
        }
    }

    private func pong(_ n: Int) {
        pings[n].pong = link.time
        pongs.removeValue(forKey: n)?(nil)
    }

    // MARK: The server's end

    /// The pane whose stream this socket carries, once the server took its HELLO or RESUME.
    var block: String?
    private var outbox: [(item: Item, left: Int)] = []
    /// What the channel may still send, and what its client read and has not said yet.
    private var room = WeakSocket.window
    private var read = 0

    /// The server sends a message on this socket.
    func push(_ data: Data) { push(.message(data), bytes: data.count) }

    /// The server closes this socket.
    func push(close code: Int) { push(.close(code), bytes: 4) }

    private func push(_ item: Item, bytes: Int) {
        outbox.append((item, bytes))
        drain()
    }

    private func drain() {
        while let first = outbox.first {
            let part = shares ? min(first.left, room) : first.left
            guard part > 0 else { return }
            if shares { room -= part }
            outbox[0].left -= part
            let whole = outbox[0].left == 0
            if whole { outbox.removeFirst() }
            down(part) { [self] in
                read += part
                if whole { arrived(first.item) }
                refill()
            }
        }
    }

    /// The client makes room again once it read half the window, while it is not too far ahead
    /// of whoever takes the messages.
    private func refill() {
        guard shares, !isOver, read >= Self.window / 2, inbox.reduce(0, { $0 + $1.bytes }) < Self.window else { return }
        let n = read
        read = 0
        flow.up.send(20) { [self] in
            room += n
            drain()
        }
    }

    private func down(_ bytes: Int, _ arrived: @escaping @MainActor () -> Void) { flow.down.send(bytes, arrived: arrived) }

    // MARK: StreamSocket

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            send(data) { if let e = $0 { c.resume(throwing: e) } else { c.resume() } }
        }
    }

    func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { c in receive { c.resume(with: $0) } }
    }

    func ping() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            ping { if let e = $0 { c.resume(throwing: e) } else { c.resume() } }
        }
    }

    func pingBehindMessages() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            ping(behindMessages: true) { if let e = $0 { c.resume(throwing: e) } else { c.resume() } }
        }
    }

    func close() { end(.frame(1000)) }
    /// URLSession's `cancel()` sends a close frame with no status; a channel just closes.
    func abort() { end(shares ? .lost : .frame(nil)) }
}

/// The control socket as `RexControl` wants it.
final class WeakControlSocket: ControlSocket, @unchecked Sendable {
    // `@unchecked`: `RexControl` uses it on the main actor only, and so does the test's link.
    let socket: WeakSocket
    var maximumMessageSize = 0
    var response: URLResponse? { nil }
    var closeReason: Data? { nil }

    init(_ socket: WeakSocket) { self.socket = socket }

    private func on<T: Sendable>(_ body: @MainActor (WeakSocket) -> T) -> T {
        MainActor.assumeIsolated { body(socket) }
    }

    var state: URLSessionTask.State { on { $0.isOver ? .completed : .running } }
    var closeCode: URLSessionWebSocketTask.CloseCode { on { .init(rawValue: $0.closeCode) ?? .invalid } }

    func resume() { on { $0.open() } }

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        guard case .string(let s) = message else { return }
        on { $0.send(Data(s.utf8), done: completionHandler) }
    }

    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void) {
        on { $0.receive { r in completionHandler(r.map { .data($0) }) } }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable ((any Error)?) -> Void) { on { $0.ping(pongReceiveHandler) } }

    func cancel() { on { $0.end($0.transport.kind == .channels ? .lost : .frame(nil)) } }
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) { on { $0.end(.frame(closeCode.rawValue)) } }
}
