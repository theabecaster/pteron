import Foundation

/// The sample's side of one control connection: a client of the sample, from its hello until
/// its socket closes. It answers the hello with a welcome, each request with exactly one
/// response, and, once the client has called `session.bootstrap`, passes it every event,
/// numbered from 1 with no gaps.
@MainActor
final class SampleClient {
    let id: String
    let token: String
    private weak var world: SampleWorld?
    /// The socket `RexControl` holds, for the sample to close.
    weak var socket: SampleControlSocket?
    private(set) var welcomed = false
    /// Events go to a client that has asked for them (`session.bootstrap`).
    var bootstrapped = false
    private(set) var seq = 0
    private(set) var closed = false
    /// The hello's `client` object, for `client.list`.
    private(set) var info: JSONObject = [:]
    var maximumMessageSize = 0
    var closeCode: URLSessionWebSocketTask.CloseCode = .invalid

    private var inbox: [(message: URLSessionWebSocketTask.Message, label: String, delivered: (@MainActor () -> Void)?)] = []
    private var receiver: (@Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void)?

    init(id: String, world: SampleWorld) {
        self.id = id
        token = "sample-" + UUID().uuidString.lowercased()
        self.world = world
    }

    // MARK: From the socket

    func received(_ message: URLSessionWebSocketTask.Message) {
        guard !closed else { return }
        let m: JSONObject?
        switch message {
        case .string(let s): m = JSONCodec.decode(s)
        case .data(let d): m = JSONCodec.decode(d)
        @unknown default: m = nil
        }
        guard let m, let world else { return }
        switch m.str("type") {
        case "hello" where !welcomed:
            welcomed = true
            info = m.obj("client") ?? [:]
            world.clientJoined(self)
            enqueue(SampleWire.welcome(clientID: id, token: token), label: "welcome")
        case "request":
            let id = m.str("id") ?? "", method = m.str("method") ?? ""
            let reply = world.handle(method, m.obj("payload") ?? [:], from: self)
            enqueue(SampleWire.response(id: id, reply.result), label: "response \(method)", delivered: reply.after)
            world.endRequest()
        default:
            break
        }
    }

    func receive(_ handler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void) {
        receiver = handler
        pump()
    }

    /// The socket was closed from the app's side.
    func cancelled(code: URLSessionWebSocketTask.CloseCode) {
        guard !closed else { return }
        closed = true
        closeCode = code
        inbox = []
        receiver = nil
        world?.clientLeft(self)
    }

    // MARK: To the socket

    /// An event, numbered next. Only after `session.bootstrap`.
    func event(_ payload: JSONObject) {
        guard bootstrapped, !closed else { return }
        seq += 1
        let type = payload.str("type") == "session_event" ? payload.obj("payload")?.obj("event")?.str("type") : payload.str("type")
        enqueue(SampleWire.event(seq: seq, payload), label: "event \(type ?? "")")
    }

    /// The sample ends the connection with a close frame: the waiting read fails.
    func drop(code: URLSessionWebSocketTask.CloseCode) {
        guard !closed else { return }
        closed = true
        closeCode = code
        inbox = []
        world?.clientLeft(self)
        let r = receiver
        receiver = nil
        r?(.failure(URLError(.networkConnectionLost)))
    }

    private func enqueue(_ m: JSONObject, label: String, delivered: (@MainActor () -> Void)? = nil) {
        inbox.append((.string(JSONCodec.encode(m)), label, delivered))
        pump()
    }

    /// Hands the oldest message to the read that waits for it. `RexControl` asks for the next
    /// read only after it has taken this one, so the order holds.
    private func pump() {
        guard !closed, let r = receiver, !inbox.isEmpty else { return }
        receiver = nil
        let next = inbox.removeFirst()
        world?.trace?(next.label)
        r(.success(next.message))
        next.delivered?()
    }
}

/// A control socket to the sample. `RexControl` makes one for each connection attempt
/// (`SampleTransport`) and calls it as it calls a `URLSessionWebSocketTask`.
///
/// `@unchecked Sendable`: `RexControl` calls every method on the main actor, and each passes
/// straight to the main-actor `SampleClient` (`assumeIsolated` traps otherwise). `state` alone
/// may also be read off the main actor (as `URLSessionTransport.finish` does), so it is kept
/// under a lock.
final class SampleControlSocket: ControlSocket, @unchecked Sendable {
    private let client: SampleClient
    private let lock = NSLock()
    private var current: URLSessionTask.State = .suspended

    init(client: SampleClient) { self.client = client }

    var state: URLSessionTask.State { lock.withLock { current } }
    private func set(_ s: URLSessionTask.State) { lock.withLock { current = s } }

    var maximumMessageSize: Int {
        get { MainActor.assumeIsolated { client.maximumMessageSize } }
        set { MainActor.assumeIsolated { client.maximumMessageSize = newValue } }
    }
    var response: URLResponse? { nil }
    var closeCode: URLSessionWebSocketTask.CloseCode { MainActor.assumeIsolated { client.closeCode } }
    var closeReason: Data? { nil }

    func resume() { set(.running) }

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        let open = state == .running
        if open { MainActor.assumeIsolated { client.received(message) } }
        completionHandler(open ? nil : URLError(.networkConnectionLost))
    }

    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void) {
        MainActor.assumeIsolated { client.receive(completionHandler) }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable ((any Error)?) -> Void) {
        let open = state == .running
        // The pong comes in a later turn, as a socket's does.
        Task { @MainActor in pongReceiveHandler(open ? nil : URLError(.networkConnectionLost)) }
    }

    func cancel() { cancel(with: .abnormalClosure, reason: nil) }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        set(.completed)
        MainActor.assumeIsolated { client.cancelled(code: closeCode) }
    }

    /// The sample ends this connection, as a server that closes with a close frame.
    @MainActor
    func drop(code: URLSessionWebSocketTask.CloseCode) {
        set(.completed)
        client.drop(code: code)
    }
}
