import Foundation

/// What a `TerminalStream` needs from the control connection: calls, whether it is connected, a
/// word when it connects again, and data sockets to the same server. `RexControl` is the real one;
/// tests use a fake, so the stream's reconnect and input rules run without a server.
@MainActor
protocol StreamLink: AnyObject {
    var isConnected: Bool { get }
    /// This client's id on the control connection: the `owner` of a pane it resized.
    var clientID: String? { get }
    /// See `RexControl.observeConnected`.
    func observeConnected(_ body: @escaping @MainActor () -> Bool)
    /// Throws a `RexError`: with `neverSent` when the request never left, with the server's code
    /// when the server refused it, and a plain local one when the connection broke after the send.
    func call(_ method: String, _ payload: JSONObject?) async throws -> JSONObject
    /// Hands a request to the socket before it returns, in the caller's turn of the main actor,
    /// and returns true; `answer` is then called once with what `call` would return or throw.
    /// Returns false, having done nothing, when the request can't leave in this turn (no
    /// connection, a delayed link, a method the server doesn't have): the caller uses `call`,
    /// which says why. Typed text leaves this way (`TerminalStream.pump`), so a key doesn't
    /// wait for a task to start.
    func start(_ method: String, _ payload: JSONObject?, answer: @escaping @MainActor (Result<JSONObject, Error>) -> Void) -> Bool
    /// A new socket to `GET /api/data` with `subprotocol`, before its handshake: a terminal stream
    /// (`rex.data.terminal.v1`) or a file's bytes (`rex.data.bytes.v1`).
    func openDataSocket(subprotocol: String) throws -> any StreamSocket
    /// The launch's spare terminal socket, for the HELLO of a fresh start, if there is one (`SpareSocket`).
    func takeSpareSocket() -> OpenedSocket?
    /// See `RexTransport.supportsSpareDataSocket`.
    var supportsSpareDataSocket: Bool { get }
    /// Returns when the control connection answers a ping; throws when it isn't connected or
    /// fails first. An upload measures the queue it adds with it (`UploadPacer`).
    func ping() async throws
    /// How long a data socket may wait for the answer to its handshake.
    var dataHandshakeWait: ProgressWait { get }
    /// The largest request the server takes (`RexControl.maxMessageBytes`).
    var maxMessageBytes: Int { get }
    /// See `RexControl.clientGeneration`: what was welcomed under an earlier count is gone.
    var clientGeneration: Int { get }
    /// Calls `done(true)` once the server has answered an attach of `session` on this connection,
    /// or `done(false)` when the wait is cancelled (`cancelAttachWait`, a lost or stopped
    /// connection, the background). Returns nil, having called nothing, when there is nothing to
    /// wait for: the session is attached already. It only waits: it asks the server nothing.
    func whenAttached(_ session: String, _ done: @escaping @MainActor (Bool) -> Void) -> Int?
    func cancelAttachWait(_ id: Int)
    /// A line for the connection log (`RexControl.onNote`).
    func note(_ event: ConnectionEvent)
    /// One ping of the control connection for an upload to pace itself by (`UploadPacer`). It
    /// only measures: whatever comes of it, the host is not dropped for it. The wait always
    /// ends.
    func paceProbe() async -> PaceSample
}

/// What came of a pacing ping.
enum PaceSample: Equatable, Sendable {
    /// The pong came: the time since the ping left is the sample.
    case answered
    /// No pong within the pong deadline: a slow sample.
    case slow
    /// No sample: not connected, lost, or the app went to the background.
    case none
}

extension StreamLink {
    var dataHandshakeWait: ProgressWait { ProgressWait(seconds: ReconnectPolicy.standard.connectDeadline) }
    /// A link with no server behind it (a replay, a test) takes what Rex takes by default.
    var maxMessageBytes: Int { 1 << 20 }

    var clientGeneration: Int { 0 }
    func whenAttached(_ session: String, _ done: @escaping @MainActor (Bool) -> Void) -> Int? { nil }
    func cancelAttachWait(_ id: Int) {}
    func note(_ event: ConnectionEvent) {}
    func takeSpareSocket() -> OpenedSocket? { nil }
    var supportsSpareDataSocket: Bool { false }

    func paceProbe() async -> PaceSample {
        (try? await ping()) != nil ? .answered : .none
    }

    func start(_ method: String, _ payload: JSONObject?, answer: @escaping @MainActor (Result<JSONObject, Error>) -> Void) -> Bool {
        false
    }
}

/// A data socket got no answer to its handshake in time.
struct HandshakeTimeout: Error {}

/// The one wait for the answer to a HELLO or RESUME, and the one end it has: the answer, the deadline, or the
/// stream moving on. Whichever comes first counts, in one turn of the main actor, and the others then do nothing. But
/// an answer that nobody has taken yet leaves the socket here, and the stream can still move on.
@MainActor
final class HandshakeClock {
    private enum End { case answered, expired, left }
    private var end: End?
    private let socket: any StreamSocket
    private let fresh: Bool
    private var deadline: Task<Void, Never>?
    /// Wakes what waits in `run`.
    private var wake: ((Result<Data?, any Error>) -> Void)?

    /// The deadline has passed.
    var expired: Bool { end == .expired }
    var isOver: Bool { end != nil }

    /// `fresh`: the socket is for a HELLO (`endSocket`).
    init(_ socket: any StreamSocket, fresh: Bool) {
        self.socket = socket
        self.fresh = fresh
    }

    /// The deadline starts here, once.
    func start(within wait: ProgressWait, sleep: @escaping @MainActor (Duration) async -> Void) {
        // It holds the clock, and so the socket: a deadline ends that also when nobody else is left to.
        deadline = Task { @MainActor in
            await wait.run { await sleep(.milliseconds(Int64(($0 * 1000).rounded()))) }
            if !Task.isCancelled { self.expireNow() }
        }
    }

    /// The HELLO or RESUME and its answer. It throws `HandshakeTimeout` once the deadline has passed and
    /// `CancellationError` after `leave()`, and doesn't wait for the socket to say that it ended.
    func run(_ steps: @escaping @MainActor () async throws -> Data?) async throws -> Data? {
        if let end { throw end == .expired ? HandshakeTimeout() : CancellationError() }
        return try await withCheckedThrowingContinuation { c in
            wake = { c.resume(with: $0) }
            Task { [weak self] in
                let answer: Result<Data?, any Error>
                do { answer = .success(try await steps()) } catch { answer = .failure(error) }
                self?.over(.answered, answer)
            }
        }
    }

    /// Ends the wait and the socket as the deadline would, now.
    func expireNow() { over(.expired, .failure(HandshakeTimeout())) }

    /// The stream moves on, and the socket ends as the deadline would end it.
    func leave() { over(.left, .failure(CancellationError())) }

    /// A RESUME's socket is dropped with no close frame, so the server keeps the stream and the token stays good.
    /// A HELLO's is closed with status 1000, which also ends a stream the server may have opened for it.
    private func endSocket() {
        if fresh { socket.close() } else { socket.abort() }
    }

    private func over(_ how: End, _ answer: Result<Data?, any Error>) {
        guard end == nil || end == .answered && how != .answered else { return }
        end = how
        deadline?.cancel()
        deadline = nil
        if how != .answered { endSocket() }
        wake?(answer)
        wake = nil
    }
}

extension StreamSocket {
    /// Sends `hello` and returns the answer, both within `wait`. No answer by then: the
    /// socket is dropped with no close frame, and `HandshakeTimeout` is thrown. For a socket
    /// that carries a file's bytes, which has no stream to keep.
    func handshake(_ hello: Data, within wait: ProgressWait,
                   sleep: @escaping @MainActor (Duration) async -> Void) async throws -> Data? {
        let clock = HandshakeClock(self, fresh: false)
        clock.start(within: wait, sleep: sleep)
        return try await clock.run {
            try await self.send(hello)
            return try await self.receive()
        }
    }
}

/// Pongs that are here before their turn: each waits until the messages before it were taken and
/// another one is asked for, so whoever reads has used them (`StreamSocket.pingBehindMessages`).
@MainActor
struct HeldPongs {
    private var waiting: [(unread: Int, pong: CheckedContinuation<Void, any Error>)] = []
    private var failure: (any Error)?

    mutating func hold(_ pong: CheckedContinuation<Void, any Error>, behind unread: Int) {
        if let failure { pong.resume(throwing: failure) } else { waiting.append((unread, pong)) }
    }

    /// A message is asked for.
    mutating func asked() {
        while let first = waiting.first, first.unread == 0 { waiting.removeFirst().pong.resume() }
    }

    /// A message was taken. With a failure no other one is asked for.
    mutating func took(_ message: Result<Data?, any Error>) {
        if case .failure(let error) = message { return fail(error) }
        for i in waiting.indices { waiting[i].unread -= 1 }
    }

    /// The socket is over: no pong counts from here on.
    mutating func fail(_ error: any Error) {
        failure = error
        let over = waiting
        waiting = []
        for w in over { w.pong.resume(throwing: error) }
    }
}

/// One data WebSocket.
@MainActor
public protocol StreamSocket: AnyObject {
    func send(_ data: Data) async throws
    /// When the socket was open. Nil: it isn't yet, or can't say.
    var opened: ContinuousClock.Instant? { get }
    /// When the first message was handed to the socket, which was open by then. Nil: it wasn't yet, or the
    /// socket can't say.
    var firstLeft: ContinuousClock.Instant? { get }
    /// The socket is over and no message ever left on it, so none can any more: what it was given may go on another
    /// one. False also for a socket that can't say.
    var provedUnsent: Bool { get }
    /// The next binary message, or nil for a text message (the server sends none). Throws when
    /// the socket closes or fails.
    func receive() async throws -> Data?
    /// Closes with status 1000, which also ends the stream on the server.
    func close()
    /// Returns when the server answers a ping; throws when the socket fails first.
    func ping() async throws
    /// As `ping()`, but the answer counts only once every message that came before it was
    /// received and the next `receive` was called: a pane that asks this has used all of them.
    func pingBehindMessages() async throws
    /// Drops the connection without a status 1000 close, so the server keeps the stream for a RESUME.
    /// A `receive` that is waiting throws.
    func abort()
    /// The server's close status, or 0 if there is none (yet).
    var closeCode: Int { get }
}

extension StreamSocket {
    public var opened: ContinuousClock.Instant? { nil }
    public var firstLeft: ContinuousClock.Instant? { nil }
    public var provedUnsent: Bool { false }

    /// For a socket whose pong keeps its place behind the messages, as URLSession's does.
    public func pingBehindMessages() async throws { try await ping() }
}

extension RexControl: StreamLink {
    var isConnected: Bool { state == .connected }

    func whenAttached(_ session: String, _ done: @escaping @MainActor (Bool) -> Void) -> Int? {
        attachWaits.wait(for: session, done)
    }

    func cancelAttachWait(_ id: Int) { attachWaits.cancel(id) }

    func note(_ event: ConnectionEvent) { onNote?(event) }

    func openDataSocket(subprotocol: String) throws -> any StreamSocket {
        guard let transport else { throw RexError.local("invalid server address") }
        // The host's one gate, here so that no caller can go around it: no data socket without
        // the control connection's welcome, and no terminal stream in the background or, after
        // it, before that connection has answered (`holdsData`). A file's socket is not held
        // then: it follows the answer to its `…_begin` call, so the connection answered a
        // moment ago, and a send the user started goes on when they leave the app.
        guard state == .connected, subprotocol != "rex.data.terminal.v1" || !holdsData else {
            throw RexError.unsent("not connected")
        }
        return dataSocket(subprotocol, over: transport)
    }

    var supportsSpareDataSocket: Bool { transport?.supportsSpareDataSocket ?? false }

    func takeSpareSocket() -> OpenedSocket? {
        state == .connected && !holdsData ? spare.take() : nil
    }

    /// The control socket of attempt `gen` has taken its hello: a launch that will show a tab opens its data socket
    /// beside the welcome. The one data socket before that, so everything `openDataSocket` asks the connection
    /// is asked of the attempt here.
    func openSpareSocket(gen: Int) {
        guard let transport, transport.supportsSpareDataSocket, !triesOnce, isUnderWay(gen), spare.mayDial(attempt: gen) else { return }
        spare.hold(dataSocket("rex.data.terminal.v1", over: transport)) { [weak self] in self?.dataHandshakeWait.seconds() ?? 0 }
    }

    private func dataSocket(_ subprotocol: String, over transport: any RexTransport) -> any StreamSocket {
        let socket = transport.dataSocket(subprotocol)
        opened(socket)
        // Only terminal streams: a file's or a tunnel's bytes are not what the delay measures.
        guard !linkDelay.isZero, subprotocol == "rex.data.terminal.v1" else { return socket }
        return DelayedStreamSocket(socket, delay: linkDelay)
    }
}

/// Holds a socket's first message until the socket is open, so that the time it left is known: URLSession takes one
/// before that too, and doesn't say when it sends it.
private final class SocketOpening: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    // `@unchecked`: everything is read and changed under `lock`.
    private let lock = NSLock()
    private var isOver = false
    private var waiting: [@Sendable () -> Void] = []
    private var openedAt: ContinuousClock.Instant?, left: ContinuousClock.Instant?

    var opened: ContinuousClock.Instant? { lock.withLock { openedAt } }
    var firstLeft: ContinuousClock.Instant? { lock.withLock { left } }
    var provedUnsent: Bool { lock.withLock { isOver && left == nil } }

    /// The socket is about to be closed: what still waits for its opening never goes.
    func close() {
        lock.withLock {
            isOver = true
            waiting = []
        }
    }

    /// Calls `send` now, or as the socket opens or fails to: on URLSession's queue, whatever the main thread does.
    func whenOpen(_ send: @escaping @Sendable () -> Void) {
        let goes = lock.withLock {
            if isOver { return true }
            if openedAt != nil { left = left ?? .now } else { waiting.append(send) }
            return openedAt != nil
        }
        if goes { send() }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        let sends = lock.withLock {
            defer { waiting = [] }
            openedAt = .now
            if !waiting.isEmpty { left = openedAt }
            return waiting
        }
        for send in sends { send() }
    }

    /// What still waits is given to the task, which answers it with its error.
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let sends = lock.withLock {
            defer { waiting = [] }
            isOver = true
            return waiting
        }
        for send in sends { send() }
    }
}

@MainActor
final class URLSessionStreamSocket: StreamSocket {
    let task: URLSessionWebSocketTask
    private let arrivals: ArrivalCount
    private let sends = SendWaits()
    private let opening = SocketOpening()

    /// `task` has not been resumed yet: this does it. `arrivals` counts each message and pong
    /// (`RexTransport.heardElsewhere`).
    init(_ task: URLSessionWebSocketTask, arrivals: ArrivalCount) {
        self.task = task
        self.arrivals = arrivals
        task.delegate = opening
        task.resume()
    }

    var opened: ContinuousClock.Instant? { opening.opened }
    var firstLeft: ContinuousClock.Instant? { opening.firstLeft }
    var provedUnsent: Bool { opening.provedUnsent }

    func send(_ data: Data) async throws {
        let task = task, opening = opening
        try await sends.wait { done in opening.whenOpen { task.send(.data(data), completionHandler: done) } }
    }

    func receive() async throws -> Data? {
        let task = self.task, arrivals = self.arrivals
        return try await withCheckedThrowingContinuation { c in
            // Once only, as the pong handler (`ResumeOnce`): the same task calls both back.
            let once = ResumeOnce(c)
            task.receive { result in
                if case .success = result { arrivals.message() }
                switch result {
                case .success(.data(let d)): once.resume(returning: d)
                case .success: once.resume(returning: nil)
                case .failure(let e): once.resume(throwing: e)
                }
            }
        }
    }

    func close() {
        opening.close()
        task.cancel(with: .normalClosure, reason: nil)
        sends.end()
    }

    func ping() async throws {
        let left = ContinuousClock.now
        try await task.awaitPong()
        arrivals.pong(after: .now - left)
    }

    func abort() {
        opening.close()
        task.cancel()
        sends.end()
    }

    var closeCode: Int { task.closeCode == .invalid ? 0 : task.closeCode.rawValue }
}
