import Foundation
import NIOCore
import RexKit

/// A computer's sockets over SSH. Each attempt of the control connection gets an SSH link of its
/// own, and everything else goes over the link of the current one: when the control socket ends,
/// so do they, which is what `RexControl` makes of a computer that is gone anyway.
///
/// A sign-in that was refused or a host key that changed ends the attempt with an `SSHFailure`, and
/// is remembered: from then on nothing is dialled (`standstill`) until the person does something.
/// Try Again (`personAsks`) is good for one more offer; a changed key has to be trusted anew. An
/// offer that got no answer is tried again as any lost connection, up to three in a row.
///
/// It signs in with the phone's key only. A password is good for one link (`SSHLink`), so no retry
/// can ever offer one.
@MainActor
public final class SSHTransport: RexTransport {
    private let place: SSHPlace
    private let key: @Sendable () throws -> SSHKey
    private let permit = Permit()
    private let gate: SignInGate
    private let current = CurrentLink()
    /// The limit of its links' steps. A test sets a shorter one.
    var limit = HeardLimit.Time.standard

    /// `key`: the phone's, read when a link offers it. `memory`: the app's one store of what it knows of computers over SSH.
    public init(place: SSHPlace, key: @escaping @Sendable () throws -> SSHKey, memory: SSHMemory) {
        self.place = place
        self.key = key
        gate = SignInGate(place: place, memory: memory, permit: permit)
    }

    public var standstill: (any Error)? { gate.standstill() }
    public func personAsks() { permit.give() }

    public var heard: UInt64 { current.heard }

    /// By the computer's name, and by its address once a connection learnt that.
    public var sharesTailnet: Bool { TailnetRange.isReached(at: place.host) || current.isOnTailnet }

    public func controlSocket() -> any ControlSocket {
        let link = SSHLink(place: place, credential: .key(key), memory: gate.memory, permit: permit, limit: limit)
        current.replace(with: link)
        return SSHWebSocket(link: link, path: "api/control", subprotocol: "rex.control.v1", ownsLink: true)
    }

    public func dataSocket(_ subprotocol: String) -> any StreamSocket { current.dataSocket(subprotocol) }

    public func tunnelSession(handshakeDeadline: @escaping @MainActor @Sendable () -> Double,
                              gate: @escaping @MainActor @Sendable () -> Bool) -> TunnelSession? {
        TunnelSession(dialer: SSHTunnelDialer(current: current), handshakeDeadline: handshakeDeadline, gate: gate)
    }

    /// A control socket that is closing ends the link itself, once its close frame is out.
    public func finish(closing: (any ControlSocket)?) {
        if closing == nil { current.replace(with: nil) }
    }
}

/// The link of the current attempt. Under a lock: a browser's tunnels are dialled off the main actor.
private final class CurrentLink: @unchecked Sendable {
    private let lock = NSLock()
    private var link: SSHLink?
    /// A link reached the computer at an address of the tailnet. Kept: the next link may not get
    /// as far.
    private var wasOnTailnet = false

    var heard: UInt64 { lock.withLock { link }?.heard ?? 0 }
    var isOnTailnet: Bool {
        lock.withLock {
            wasOnTailnet = wasOnTailnet || link?.isOnTailnet == true
            return wasOnTailnet
        }
    }

    func replace(with new: SSHLink?) {
        let old = lock.withLock {
            defer { link = new }
            wasOnTailnet = wasOnTailnet || link?.isOnTailnet == true
            return link
        }
        old?.close()
    }

    /// Opening, before its handshake. With no link there is nothing to open it on, and its first
    /// send says so.
    func dataSocket(_ subprotocol: String) -> SSHDataSocket {
        let link = lock.withLock { self.link }
        let socket = link.map { SSHWebSocket(link: $0, path: "api/data", subprotocol: subprotocol, ownsLink: false) }
        socket?.resume()
        return SSHDataSocket(socket)
    }
}

/// A terminal's, a file's or a tunnel's data socket. Not bound to the main actor, as a tunnel's
/// must not be.
nonisolated final class SSHDataSocket: StreamSocket, TunnelSocket {
    private let socket: SSHWebSocket?

    init(_ socket: SSHWebSocket?) { self.socket = socket }

    func send(_ data: Data) async throws {
        let socket = try opened()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            socket.send(.data(data)) { error in
                // Nobody sends on a data socket again after an error, so its reason is enough.
                if let error { c.resume(throwing: (error as? SendFateUnknown)?.reason ?? error) } else { c.resume() }
            }
        }
    }

    func receive() async throws -> Data? {
        let socket = try opened()
        return try await withCheckedThrowingContinuation { c in
            socket.receive { result in
                c.resume(with: result.map { if case .data(let d) = $0 { d } else { nil } })
            }
        }
    }

    func ping() async throws { try await ping(behindMessages: false) }

    func pingBehindMessages() async throws { try await ping(behindMessages: true) }

    private func ping(behindMessages: Bool) async throws {
        let socket = try opened()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            socket.sendPing(behindMessages: behindMessages) { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
    }

    func close() { socket?.cancel(with: .normalClosure, reason: nil) }
    func abort() { socket?.cancel() }

    var closeCode: Int {
        let code = socket?.closeCode ?? .invalid
        return code == .invalid ? 0 : code.rawValue
    }

    private func opened() throws -> SSHWebSocket {
        guard let socket else { throw RexError.unsent("not connected") }
        return socket
    }
}

/// One browser's tunnel sockets, each a channel of the computer's link.
private final class SSHTunnelDialer: TunnelDialer, @unchecked Sendable {
    // `@unchecked`: `sockets` and `over` are read and written under `lock`.
    private final class Weak {
        weak var socket: SSHDataSocket?
        init(_ s: SSHDataSocket) { socket = s }
    }

    private let current: CurrentLink
    private let lock = NSLock()
    private var sockets: [Weak] = []
    private var over = false

    init(current: CurrentLink) { self.current = current }

    func dial() -> any TunnelSocket {
        let socket = lock.withLock { over } ? SSHDataSocket(nil) : current.dataSocket(BytesStream.subprotocol)
        let late = lock.withLock {
            sockets.removeAll { $0.socket == nil }
            sockets.append(Weak(socket))
            return over
        }
        if late { socket.abort() }
        return socket
    }

    func abortAll() {
        let all = lock.withLock {
            defer { sockets = [] }
            return sockets
        }
        for s in all { s.socket?.abort() }
    }

    func invalidate() {
        lock.withLock { over = true }
        abortAll()
    }
}
