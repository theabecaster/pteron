import Foundation

/// What the system is told of a socket's traffic.
public enum SocketClass: String, Sendable {
    case normal = "default"
    /// It gives way: the phone announces a small window while the line has a queue, so that what the person does
    /// needn't wait behind it (docs/terminal.md, Parking).
    case background
}

/// How the sockets of one computer's connection are made. `RexControl` decides when a socket may
/// open and what becomes of it (the gate, the generations, the deadlines, the retries); a
/// transport only makes it. `URLSessionTransport` is every computer's that has an HTTPS address,
/// `SampleTransport` the sample computer's, and RexSSH's `SSHTransport` a computer's reached over SSH.
@MainActor
public protocol RexTransport: AnyObject {
    /// The control socket of one connection attempt, not yet resumed.
    func controlSocket() -> any ControlSocket
    /// A data socket (`GET /api/data`) with a subprotocol, open and before its handshake.
    func dataSocket(_ subprotocol: String) -> any StreamSocket
    /// The same with a traffic class, where each socket is a connection of its own. Otherwise the class means nothing.
    func dataSocket(_ subprotocol: String, of kind: SocketClass) -> any StreamSocket
    /// What carries one browser's tunnel connections, with the host's deadline and gate
    /// (`TunnelSession`). Nil for a computer that has no tunnels.
    func tunnelSession(handshakeDeadline: @escaping @MainActor @Sendable () -> Double,
                       gate: @escaping @MainActor @Sendable () -> Bool) -> TunnelSession?
    /// Why no attempt may be made at all until the person does something, nil when one may. Asked
    /// before each attempt: with an answer nothing is dialled, and the connection stops as with
    /// that failure.
    var standstill: (any Error)? { get }
    /// The person saw how the last attempt ended and asks for another one.
    func personAsks()
    /// Grows whenever anything at all comes from the computer, on whichever socket. For a
    /// transport whose sockets share one connection, where a pong can wait behind other bytes; it
    /// stays 0 on one whose sockets don't.
    var heard: UInt64 { get }
    /// Grows with each message and pong of the data and tunnel sockets, on a transport where each
    /// socket has its own connection: a sign that the path lives while the control socket is
    /// stuck. Stays 0 where `heard` counts everything.
    var heardElsewhere: UInt64 { get }
    /// Those of them that were pongs soon after their ping (`ReconnectPolicy.freshPong`).
    var pongsElsewhere: UInt64 { get }
    /// Whether the way to the computer is the tailnet. Its silence then says something about the
    /// tunnel and its welcome too (`ReconnectGovernor`).
    var sharesTailnet: Bool { get }
    /// No socket is asked for after this. `closing`, the last control socket, was just asked to
    /// close: what it runs on is freed once it has.
    func finish(closing: (any ControlSocket)?)
}

extension RexTransport {
    public func dataSocket(_ subprotocol: String, of kind: SocketClass) -> any StreamSocket { dataSocket(subprotocol) }
    public var standstill: (any Error)? { nil }
    public func personAsks() {}
    public var heard: UInt64 { 0 }
    public var heardElsewhere: UInt64 { 0 }
    public var pongsElsewhere: UInt64 { 0 }
    public var sharesTailnet: Bool { true }
}

/// Counts what arrives on sockets, from any thread.
final class ArrivalCount: @unchecked Sendable {
    // `@unchecked`: the counts are only touched under `lock`.
    private let lock = NSLock()
    private var all: UInt64 = 0
    private var fresh: UInt64 = 0

    var value: UInt64 { lock.withLock { all } }
    var freshPongs: UInt64 { lock.withLock { fresh } }

    func message() { lock.withLock { all &+= 1 } }

    /// The pong of a ping that left `took` ago, time in which the app was suspended included.
    func pong(after took: Duration) {
        lock.withLock {
            all &+= 1
            if took <= .seconds(ReconnectPolicy.freshPong) { fresh &+= 1 }
        }
    }
}

/// WebSockets to the server's address, on one URLSession that the control socket and the data
/// sockets share.
@MainActor
final class URLSessionTransport: RexTransport {
    private let base: URL
    private let session: URLSession
    private let arrivals = ArrivalCount()

    var heardElsewhere: UInt64 { arrivals.value }
    var pongsElsewhere: UInt64 { arrivals.freshPongs }

    /// Nil when `address` is no server address (`RexControl.webSocketBase`).
    init?(address: String) {
        guard let base = RexControl.webSocketBase(for: address) else { return nil }
        self.base = base
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 20
        session = URLSession(configuration: cfg)
    }

    func controlSocket() -> any ControlSocket {
        session.webSocketTask(with: base.appendingPathComponent("api/control"), protocols: ["rex.control.v1"])
    }

    func dataSocket(_ subprotocol: String) -> any StreamSocket { dataSocket(subprotocol, of: .normal) }

    func dataSocket(_ subprotocol: String, of kind: SocketClass) -> any StreamSocket {
        let url = base.appendingPathComponent("api/data"), task: URLSessionWebSocketTask
        if kind == .background {
            // Only a request has a class, and a task made from one takes the subprotocol from its header.
            // Never from a cache, as the system makes the other kind's request.
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue(subprotocol, forHTTPHeaderField: "Sec-WebSocket-Protocol")
            request.networkServiceType = .background
            task = session.webSocketTask(with: request)
        } else {
            task = session.webSocketTask(with: url, protocols: [subprotocol])
        }
        task.maximumMessageSize = 1 << 20
        return URLSessionStreamSocket(task, arrivals: arrivals)
    }

    func tunnelSession(handshakeDeadline: @escaping @MainActor @Sendable () -> Double,
                       gate: @escaping @MainActor @Sendable () -> Bool) -> TunnelSession? {
        TunnelSession(base: base, arrivals: arrivals, handshakeDeadline: handshakeDeadline, gate: gate)
    }

    /// The longest `finish` waits for the socket to finish closing before it drops it.
    private static let closeLimit: TimeInterval = 1.5

    /// Releases the URLSession, which otherwise keeps its delegate queue and connection pool for
    /// the life of the process.
    func finish(closing: (any ControlSocket)?) {
        // `disconnect` asked the socket to close with a close frame. The session must outlive
        // that: cancelling it at once drops the TCP connection under the frame, and the server
        // then sees a client that vanished instead of one that left. So wait for the socket task
        // itself to finish (the frame is out and the connection is down), and only then end the
        // session. The limit covers a server that stopped reading, and a socket cancelled before
        // it finished opening, whose connection would otherwise stay in the session's pool.
        let session = session
        session.finishTasksAndInvalidate()
        let deadline = Date().addingTimeInterval(Self.closeLimit)
        Task.detached { [weak closing] in
            while let state = closing?.state, state != .completed, Date() < deadline {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            session.invalidateAndCancel()
        }
    }
}
