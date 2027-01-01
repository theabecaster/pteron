import Foundation
@testable import RexKit

/// As much of Rex as a control connection and its panes need, for a `WeakLink`: clients that go
/// on with their token, calls, and streams with HELLO, RESUME and a snapshot of a chosen size. It
/// does everything at once: all delay is the link's.
@MainActor
final class WeakRexServer {
    /// How long a client, and a stream, is kept after its connection is lost.
    static let keeps: Double = 60
    /// From a WELCOME to the first bytes behind it, as Rex 1.0.1 has it (0.5 to 1.2 ms measured). A ping
    /// that comes with the RESUME is answered in between.
    var beforeReplay = 0.001
    /// A data socket that says nothing is ended after this.
    static let silentSocket: Double = 5

    private struct Client {
        let id: String
        var token: String
        var socket: WeakSocket?
        var sessions: Set<String> = []
    }

    private struct Stream {
        let block: String, client: String, nonce: UInt64
        var token: [UInt8]
        /// Everything the stream ever said: a RESUME goes on in it.
        var log: [UInt8]
        /// How much of it was written to a socket. A RESUME that counts less is refused, whatever became of the
        /// rest: Rex keeps only what it said since (1.0.1, measured).
        var written = 0
        var socket: WeakSocket?
        /// Counts its sockets, so an old one's end says nothing about a new one.
        var turn = 0
        /// The first bytes after the WELCOME have been written: what the program writes goes out behind them.
        var speaks = false
    }

    private let clock: FakeControlClock
    /// The size of the whole reply to a method, where it isn't small.
    var replyBytes: [String: Int] = [:]
    /// It turns every client away for good.
    var admitsNobody = false
    /// The history in a new stream's snapshot.
    var snapshotBytes = 300_000
    /// Rex cuts what a stream has to say at once, a snapshot or what a RESUME missed, every so many bytes.
    static let mostInAMessage = 65_536
    /// The most one message holds of what a program writes while its pane is connected.
    var messageBytes = 4096

    private var clients: [Client] = []
    private var streams: [Stream] = []
    private var tickets: [[UInt8]: (client: String, block: String)] = [:]
    private var greeted: Set<ObjectIdentifier> = []
    /// The one client whose size each pane has (`session.own_block`).
    private var owners: [String: String] = [:]
    private var serial: UInt64 = 0

    // What it saw.
    private(set) var welcomes: [(id: String, resumed: Bool)] = []
    private(set) var calls: [(method: String, at: Double)] = []
    /// What its programs were sent, in order.
    private(set) var typed: [(text: String, block: String, at: Double)] = []
    private(set) var snapshots = 0
    private(set) var resumes = 0
    private(set) var refusals: [UInt8] = []

    init(clock: FakeControlClock) { self.clock = clock }

    func opened(_ socket: WeakSocket) {
        guard !socket.isControl else { return }
        clock.after(Self.silentSocket) { [self] in
            if !greeted.contains(ObjectIdentifier(socket)) { refuse(socket, 0x05) }
        }
    }

    func received(_ data: Data, on socket: WeakSocket) {
        if socket.isControl { control(data, on: socket) } else { pane([UInt8](data), on: socket) }
    }

    /// The end of a client's socket reached the server.
    func ended(_ socket: WeakSocket, _ how: WeakSocket.End) {
        greeted.insert(ObjectIdentifier(socket))
        if socket.isControl {
            guard let i = clients.firstIndex(where: { $0.socket === socket }) else { return }
            let id = clients[i].id
            if case .frame = how { return leave(id) }
            clients[i].socket = nil
            clock.after(Self.keeps) { [self] in
                if clients.contains(where: { $0.id == id && $0.socket == nil }) { leave(id) }
            }
        } else {
            guard let i = streams.firstIndex(where: { $0.socket === socket }) else { return }
            if how == .frame(1000) {
                streams.remove(at: i)
                return
            }
            streams[i].socket = nil
            let nonce = streams[i].nonce, turn = streams[i].turn
            clock.after(Self.keeps) { [self] in
                streams.removeAll { $0.nonce == nonce && $0.turn == turn && $0.socket == nil }
            }
        }
    }

    /// The client is gone, and its streams with it.
    private func leave(_ id: String) {
        clients.removeAll { $0.id == id }
        for s in streams where s.client == id { s.socket?.push(close: 1008) }
        streams.removeAll { $0.client == id }
    }

    // MARK: Control

    private func control(_ data: Data, on socket: WeakSocket) {
        guard let m = JSONCodec.decode(data) else { return }
        if m.str("type") == "hello" { return hello(token: m.str("reconnect_token"), on: socket) }
        guard let c = clients.firstIndex(where: { $0.socket === socket }), let method = m.str("method") else { return }
        let payload = m.obj("payload")
        calls.append((payload?.str("method") ?? method, clock.now.timeIntervalSinceReferenceDate))
        var reply: JSONObject = ["type": "response", "id": m.str("id") ?? "", "payload": [:] as JSONObject]
        if let text = payload?.obj("args")?.str("data") {
            typed.append((text, payload?.str("block_id") ?? "", clock.now.timeIntervalSinceReferenceDate))
        }
        if method == "session.bootstrap", let named = payload?["attach_session_ids"] as? [String] {
            reply["payload"] = ["attached_sessions": named.map { ["session": ["session_id": $0] as JSONObject] as JSONObject }] as JSONObject
        }
        clients[c].sessions.formUnion(AttachWaits.attaches(method: method, payload: payload, answer: reply.obj("payload")))
        for block in payload?["block_ids"] as? [String] ?? [] {
            if method == "session.own_block" { owners[block] = clients[c].id }
            if method == "session.disown_block", owners[block] == clients[c].id { owners[block] = nil }
        }
        if method == "data.connect" {
            if clients[c].sessions.contains(payload?.str("session_id") ?? "") {
                let ticket = number()
                tickets[ticket] = (clients[c].id, payload?.str("block_id") ?? "")
                reply["payload"] = ["ticket": Data(ticket).base64EncodedString()] as JSONObject
            } else {
                reply["error"] = ["code": "conflict", "message": "not attached", "status": 409] as JSONObject
            }
        }
        if let bytes = replyBytes[method] {
            let bare = JSONCodec.data(reply).count
            reply["payload"] = ["fill": String(repeating: "x", count: max(0, bytes - bare - 9))] as JSONObject
        }
        socket.push(JSONCodec.data(reply))
    }

    private func hello(token: String?, on socket: WeakSocket) {
        if admitsNobody { return socket.push(close: 4001) }
        let next = "token-\(welcomes.count + 1)"
        let known = token.flatMap { t in clients.firstIndex { $0.token == t } }
        let id: String
        if let known {
            id = clients[known].id
            clients[known].token = next
            clients[known].socket = socket
        } else {
            id = "client:\(welcomes.count + 1)"
            clients.append(Client(id: id, token: next, socket: socket))
        }
        welcomes.append((id, known != nil))
        var client: JSONObject = ["id": id, "reconnect_token": next]
        if known != nil { client["resumed"] = true }
        socket.push(JSONCodec.data([
            "type": "welcome", "protocol": "rex.control.v1", "api_revision": RexControl.apiRevision,
            "api_server_revision": RexControl.apiRevision, "client": client,
            "limits": ["max_message_bytes": 1 << 20] as JSONObject,
        ] as JSONObject))
    }

    // MARK: Panes

    private func number() -> [UInt8] {
        serial += 1
        return Self.bytes(serial) + Self.bytes(0)
    }

    private static func bytes(_ n: UInt64) -> [UInt8] { (0..<8).map { UInt8((n >> (8 * UInt64($0))) & 0xff) } }

    private func refuse(_ socket: WeakSocket, _ reason: UInt8) {
        refusals.append(reason)
        greeted.insert(ObjectIdentifier(socket))
        socket.push(Data([0x82, reason]))
        socket.push(close: reason == 0x05 ? 1002 : 1008)
    }

    private func pane(_ b: [UInt8], on socket: WeakSocket) {
        greeted.insert(ObjectIdentifier(socket))
        let key = Array(b.dropFirst().prefix(16))
        if b.first == 0x01 {
            guard let ticket = tickets.removeValue(forKey: key) else { return refuse(socket, 0x01) }
            if streams.contains(where: { $0.block == ticket.block && $0.client == ticket.client && $0.socket != nil }) {
                return refuse(socket, 0x02)
            }
            streams.removeAll { $0.block == ticket.block && $0.client == ticket.client }
            snapshots += 1
            serial += 1
            let nonce = serial
            let resize = #"{"type":"resize","cols":80,"rows":24,"owner":"client:mac"}"#
            let log = Snapshots.envelope + Snapshots.record(tag: 5)
                + Snapshots.record(tag: 3, payload: [UInt8](repeating: 0x20, count: snapshotBytes)) + Snapshots.record(tag: 6)
                + Array("\u{1b}_rex1;\(nonce);\(resize)\u{1b}\\".utf8)
            streams.append(Stream(block: ticket.block, client: ticket.client, nonce: nonce, token: [], log: log))
            attach(socket, to: streams.count - 1, from: 0)
        } else {
            let count = b.dropFirst(17).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            guard let i = streams.firstIndex(where: { $0.token == key }) else { return refuse(socket, 0x03) }
            guard count >= streams[i].written, count <= streams[i].log.count else {
                streams.remove(at: i)
                return refuse(socket, 0x03)
            }
            resumes += 1
            attach(socket, to: i, from: Int(count))
        }
    }

    private func attach(_ socket: WeakSocket, to i: Int, from: Int) {
        streams[i].socket = socket
        socket.block = streams[i].block
        streams[i].turn += 1
        streams[i].token = number()
        let ms = UInt64(Self.keeps * 1000)
        socket.push(Data([0x81] + streams[i].token + [0, 0, 0] + Self.bytes(ms).prefix(4) + Self.bytes(streams[i].nonce)))
        streams[i].speaks = false
        let nonce = streams[i].nonce, turn = streams[i].turn
        clock.after(beforeReplay) { [self] in
            guard let i = streams.firstIndex(where: { $0.nonce == nonce && $0.turn == turn && $0.socket === socket }) else { return }
            streams[i].speaks = true
            say(from: from, of: i, on: socket, cut: Self.mostInAMessage)
        }
    }

    private func say(from: Int, of i: Int, on socket: WeakSocket, cut: Int) {
        streams[i].written = streams[i].log.count
        var rest = streams[i].log[from...]
        while !rest.isEmpty {
            socket.push(Data(rest.prefix(cut)))
            rest = rest.dropFirst(cut)
        }
    }

    /// A program in the pane writes `count` bytes now.
    func write(_ count: Int, in block: String) { add([UInt8](repeating: 0x2e, count: count), to: block) { _ in true } }

    /// The pane's owner made it this wide, and every stream of it says so and whose size it is.
    func resize(cols: Int, in block: String) {
        let owner = owners[block] ?? "client:mac"
        for s in streams where s.block == block {
            let json = #"{"type":"resize","cols":\#(cols),"rows":24,"owner":"\#(owner)"}"#
            add(Array("\u{1b}_rex1;\(s.nonce);\(json)\u{1b}\\".utf8), to: block) { $0 == s.nonce }
        }
    }

    private func add(_ bytes: [UInt8], to block: String, where isMeant: (UInt64) -> Bool) {
        for i in streams.indices where streams[i].block == block && isMeant(streams[i].nonce) {
            let from = streams[i].log.count
            streams[i].log += bytes
            if streams[i].speaks, let socket = streams[i].socket { say(from: from, of: i, on: socket, cut: messageBytes) }
        }
    }
}
