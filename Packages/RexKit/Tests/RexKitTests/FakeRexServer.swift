import Foundation
import Network
import RexKit

/// A test's listener didn't come up or go away in time. Thrown, it fails the test with the state.
struct ListenerStuck: Error, CustomStringConvertible {
    let waitedFor: String
    let state: String
    var description: String { "the test's listener is not \(waitedFor): \(state)" }
}

extension NWListener {
    /// Starts it on `queue`, a serial one, and returns its port once it is ready. Never waits
    /// longer than `limit` seconds.
    func listen(on queue: DispatchQueue, limit: TimeInterval = 60) async throws -> UInt16 {
        try await reach("ready", on: queue, limit: limit, act: { $0.start(queue: queue) }) {
            if case .ready = $0 { true } else { false }
        }
        return port?.rawValue ?? 0
    }

    /// Cancels it and returns once nothing listens any more. Never waits longer than `limit`.
    func end(on queue: DispatchQueue, limit: TimeInterval = 60) async throws {
        try await reach("cancelled", on: queue, limit: limit, act: { $0.cancel() }) {
            if case .cancelled = $0 { true } else { false }
        }
    }

    private func reach(_ what: String, on queue: DispatchQueue, limit: TimeInterval, act: @escaping @Sendable (NWListener) -> Void,
                       done: @escaping @Sendable (State) -> Bool) async throws {
        // `@unchecked`: used on `queue` alone, where the listener tells its states.
        final class Wait: @unchecked Sendable {
            var waiter: CheckedContinuation<Void, any Error>?
            /// The first of ready, failed and the time limit; whatever comes later finds nobody.
            func end(_ result: Result<Void, any Error>) {
                waiter?.resume(with: result)
                waiter = nil
            }
        }
        let wait = Wait()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
            queue.async {
                wait.waiter = c
                self.stateUpdateHandler = { state in
                    if done(state) {
                        wait.end(.success(()))
                    } else {
                        switch state {
                        case .failed, .cancelled: wait.end(.failure(ListenerStuck(waitedFor: what, state: "\(state)")))
                        default: break
                        }
                    }
                }
                act(self)
                queue.asyncAfter(deadline: .now() + limit) {
                    wait.end(.failure(ListenerStuck(waitedFor: what, state: "\(self.state) after \(Int(limit)) s")))
                }
            }
        }
    }
}

/// A Rex control server in this process, for tests: it answers a hello with the welcome of the
/// revision it plays, answers requests from a table, sends events and closes with a code and a
/// reason. The app's tests compile this file too (project.yml), so it uses RexKit's public API only.
final class FakeRexServer: @unchecked Sendable {
    // `@unchecked`: every stored property is read and written on `queue`.

    enum Reply {
        case result(JSONObject)
        case error(code: String, status: Int)
        /// No answer: the call stays open.
        case none
    }

    struct Request {
        var method: String
        var payload: JSONObject
    }

    private let queue = DispatchQueue(label: "test.fake-rex")
    private let listener: NWListener
    private var connections: [NWConnection] = []
    /// Those that opened with a ticket: an upload's file.
    private var uploads: [NWConnection] = []
    private var revision: Int?
    private var serverRevision: Int?
    private var features: [String]?
    private var refusal: (code: UInt16, reason: String)?
    private var replies: [String: Reply] = [:]
    private var fallback: Reply = .error(code: "method_not_found", status: 404)
    private var delays: [String: Double] = [:]
    private var holds: Set<String> = []
    private var held: [() -> Void] = []
    private var handler: (@Sendable (Request) -> Reply?)?
    private var hellos: [JSONObject] = []
    private var helloBytes: [Int] = []
    private var received: [Request] = []
    private var seq = 0
    /// Every message read from a client, the undecodable ones too; whether a read is waiting;
    /// the error that ended the reads of a connection.
    private var frames = 0
    private var reading = 0
    private var readError: String?
    private var clients = 0
    private let maxMessageBytes: Int
    private var largest = 0
    private var tooLarge = 0

    /// `revision` is the welcome's `api_revision`; nil leaves the field out, as servers from
    /// before revisions do. `serverRevision` is `api_server_revision`, left out when nil.
    /// `maxMessageBytes` is the welcome's `limits.max_message_bytes`: a larger message closes
    /// its connection with 1009, as Rex does (Rex's default is 1 MiB, its smallest 64 KiB).
    init(revision: Int? = 18, serverRevision: Int? = nil, features: [String]? = nil,
         maxMessageBytes: Int = 1_048_576) throws {
        self.revision = revision
        self.serverRevision = serverRevision
        self.features = features
        self.maxMessageBytes = maxMessageBytes
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        // Takes any message, so that it can close for one over the limit itself.
        ws.maximumMessageSize = 64 * 1024 * 1024
        ws.setClientRequestHandler(queue) { protocols, _ in
            NWProtocolWebSocket.Response(status: .accept, subprotocol: protocols.first)
        }
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        // On the loopback address alone, where `start()` sends the client. A listener on every
        // address can be given a port that another program already holds on 127.0.0.1, and a
        // connection to 127.0.0.1 then reaches that program instead of this server.
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            self.connections.append(c)
            guard self.opensAfter > 0 else { return self.open(c) }
            self.queue.asyncAfter(deadline: .now() + self.opensAfter) { self.open(c) }
        }
    }

    /// Starts listening and returns the address to connect to.
    func start() async throws -> String { "http://127.0.0.1:\(try await listener.listen(on: queue))" }

    func stop() {
        queue.sync {
            listener.cancel()
            for c in connections { c.cancel() }
            connections = []
        }
    }

    // MARK: Script

    /// A connection's opening handshake is answered that many seconds late. Set before `start()`.
    var opensAfter = 0.0
    /// False: a data connection is taken and never answered. Set before `start()`.
    var answersData = true
    /// False: the welcome names no client. Set before `start()`.
    var namesClient = true
    /// True: a hello with a token is given its client again, and the welcome says so, inside `client` as Rex does.
    /// Any other welcome leaves the word out, as Rex does for a token it doesn't know. Set before `start()`.
    var resumesClients = false

    /// The revision the next welcome names: the server was updated or downgraded.
    func play(revision: Int?, serverRevision: Int? = nil) {
        queue.sync { self.revision = revision; self.serverRevision = serverRevision }
    }

    /// From now on a hello is answered with this close instead of a welcome. Nil welcomes again.
    func refuse(code: UInt16, reason: String) { queue.sync { refusal = (code, reason) } }
    func acceptAgain() { queue.sync { refusal = nil } }

    func reply(_ method: String, _ reply: Reply) { queue.sync { replies[method] = reply } }
    func reply(_ method: String, _ result: JSONObject) { reply(method, .result(result)) }
    /// Answers to this method, "hello" for the welcome, leave that many seconds late. 0 answers at once again.
    func delay(_ method: String, seconds: Double) { queue.sync { delays[method] = seconds } }
    /// The answers to these methods stay here until `release()`, which sends them in order and holds no more.
    func hold(_ methods: [String]) { queue.sync { holds = Set(methods) } }
    func release() {
        queue.sync {
            holds = []
            for send in held { send() }
            held = []
        }
    }
    /// What a method without an entry gets. A real server says `method_not_found`.
    func replyOtherwise(_ reply: Reply) { queue.sync { fallback = reply } }
    /// Asked first for every request; nil falls through to the table.
    func onRequest(_ body: @escaping @Sendable (Request) -> Reply?) { queue.sync { handler = body } }

    /// Sends a top-level event to every connection.
    func send(event type: String, _ payload: JSONObject = [:]) {
        queue.sync {
            seq += 1
            let m: JSONObject = ["type": "event", "seq": seq, "payload": ["type": type, "payload": payload] as JSONObject]
            for c in connections { sendText(c, JSONCodec.encode(m)) }
        }
    }

    /// Sends an event wrapped in `session_event`.
    func send(session: String, event type: String, _ payload: JSONObject = [:]) {
        send(event: "session_event", ["session_id": session, "event": ["type": type, "payload": payload] as JSONObject])
    }

    /// Closes every connection with a close frame.
    func close(code: UInt16, reason: String) {
        queue.sync {
            for c in connections { sendClose(c, code: code, reason: reason) }
            connections = []
        }
    }

    /// Cuts every connection with no close frame, as a network that went away does.
    func dropAll() {
        queue.sync {
            for c in connections { c.cancel() }
            connections = []
        }
    }

    // MARK: What it saw

    var helloCount: Int { queue.sync { hellos.count } }
    var lastHello: JSONObject? { queue.sync { hellos.last } }
    var lastHelloBytes: Int { queue.sync { helloBytes.last ?? 0 } }
    var requests: [Request] { queue.sync { received } }
    /// The `seq` of the last event sent on the current connections.
    var eventSeq: Int { queue.sync { seq } }
    var connectionCount: Int { queue.sync { connections.count } }
    /// What the reads saw, for a failure's message.
    var reads: String { queue.sync { "frames \(frames) waiting \(reading) error \(readError ?? "-")" } }
    func count(_ method: String) -> Int { queue.sync { received.filter { $0.method == method }.count } }
    func calls(_ method: String) -> [JSONObject] { queue.sync { received.filter { $0.method == method }.map(\.payload) } }
    func forget() { queue.sync { received = [] } }
    /// The largest message a client sent, in bytes, and how many were over the limit.
    var largestMessage: Int { queue.sync { largest } }
    var messagesTooLarge: Int { queue.sync { tooLarge } }

    // MARK: Socket

    private func open(_ c: NWConnection) {
        c.start(queue: queue)
        receive(c)
    }

    private func receive(_ c: NWConnection) {
        reading += 1
        c.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            self.reading -= 1
            self.frames += 1
            if error == nil, self.takesUpload(c, data ?? Data()) { return }
            guard error == nil, let data else {
                self.readError = error.map { "\($0)" } ?? "no data"
                return
            }
            self.largest = max(self.largest, data.count)
            if data.count > self.maxMessageBytes {
                self.tooLarge += 1
                self.sendClose(c, code: 1009, reason: "message exceeds limit")
                self.connections.removeAll { $0 === c }
                return
            }
            guard let m = JSONCodec.decode(data) else { self.receive(c); return }
            switch m.str("type") {
            case "hello":
                self.hellos.append(m)
                self.helloBytes.append(data.count)
                if let r = self.refusal {
                    self.sendClose(c, code: r.code, reason: r.reason)
                    self.connections.removeAll { $0 === c }
                    return
                }
                let resumed = self.resumesClients && m["reconnect_token"] != nil
                if !resumed { self.clients += 1 }
                self.seq = 0
                var client: JSONObject = ["id": "client:test-\(self.clients)", "reconnect_token": "t\(self.clients)"]
                if resumed { client["resumed"] = true }
                var w: JSONObject = [
                    "type": "welcome", "protocol": "rex.control.v1",
                    "limits": ["max_message_bytes": self.maxMessageBytes] as JSONObject, "client": client,
                ]
                if !self.namesClient { w["client"] = nil }
                if let r = self.revision { w["api_revision"] = r }
                if let r = self.serverRevision { w["api_server_revision"] = r }
                if let f = self.features { w["features"] = f }
                let text = JSONCodec.encode(w)
                self.answer(c, text, after: self.delays["hello"])
            case "request":
                let req = Request(method: m.str("method") ?? "", payload: m.obj("payload") ?? [:])
                self.received.append(req)
                let reply = self.handler?(req) ?? self.replies[req.method] ?? self.fallback
                var out: JSONObject = ["type": "response", "id": m.str("id") ?? "", "seq": self.seq]
                switch reply {
                case .result(let r): out["payload"] = r
                case .error(let code, let status):
                    out["error"] = ["code": code, "message": "\(req.method): \(code)", "status": status] as JSONObject
                case .none: self.receive(c); return
                }
                let text = JSONCodec.encode(out)
                if self.holds.contains(req.method) {
                    self.held.append { self.sendText(c, text) }
                } else {
                    self.answer(c, text, after: self.delays[req.method])
                }
            default:
                break
            }
            self.receive(c)
        }
    }

    /// A data connection: any ticket is welcome, and the empty message after a file's bytes is
    /// answered with the close that says the file is in place. False for a control connection.
    private func takesUpload(_ c: NWConnection, _ data: Data) -> Bool {
        guard answersData else { return false }
        if uploads.contains(where: { $0 === c }) {
            if data.isEmpty {
                uploads.removeAll { $0 === c }
                connections.removeAll { $0 === c }
                sendClose(c, code: 1000, reason: "")
            } else {
                receive(c)
            }
            return true
        }
        guard data.count == 17, data.first == 0x01 else { return false }
        uploads.append(c)
        let meta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let ctx = NWConnection.ContentContext(identifier: "binary", metadata: [meta])
        c.send(content: Data([0x81] + [UInt8](repeating: 0, count: 31)), contentContext: ctx, completion: .idempotent)
        receive(c)
        return true
    }

    private func answer(_ c: NWConnection, _ text: String, after late: Double?) {
        guard let late, late > 0 else { return sendText(c, text) }
        queue.asyncAfter(deadline: .now() + late) { self.sendText(c, text) }
    }

    private func sendText(_ c: NWConnection, _ text: String) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "text", metadata: [meta])
        c.send(content: Data(text.utf8), contentContext: ctx, completion: .idempotent)
    }

    private func sendClose(_ c: NWConnection, code: UInt16, reason: String) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        meta.closeCode = (try? NWProtocolWebSocket.CloseCode(rawValue: code)) ?? .protocolCode(.policyViolation)
        let ctx = NWConnection.ContentContext(identifier: "close", metadata: [meta])
        c.send(content: Data(reason.utf8), contentContext: ctx, completion: .contentProcessed { _ in
            // The close frame is out; end the connection once the client has had it.
            self.queue.asyncAfter(deadline: .now() + 0.3) { c.cancel() }
        })
    }
}
