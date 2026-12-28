import Foundation
import Network

/// Rex's `/api/data` in this process, as far as a data socket is concerned: HELLO and RESUME get
/// a WELCOME, `flood` sends bytes, and everything else comes back as it was. The WebSocket is
/// Apple's, so ours is held to an implementation that isn't the one it is built from.
final class FakeDataServer: @unchecked Sendable {
    // `@unchecked`: every stored property is read and written on `queue`.

    enum End: Equatable {
        /// The client closed with this code.
        case closed(Int)
        /// The connection went away with no close frame: Rex keeps such a stream for a RESUME.
        case vanished
    }

    static let token = [UInt8](repeating: 7, count: 16)

    private let queue = DispatchQueue(label: "test.fake-data")
    private let listener: NWListener
    private var connections: [NWConnection] = []
    private var _ends: [End] = []
    private var _resumes: [UInt64] = []
    private var _paths: [String] = []
    private var _bytes = 0
    private var _sent = 0

    var ends: [End] { queue.sync { _ends } }
    /// The byte count each RESUME came with.
    var resumes: [UInt64] { queue.sync { _resumes } }
    /// The bytes of the messages received, and of the flood that the network took.
    var received: Int { queue.sync { _bytes } }
    var sent: Int { queue.sync { _sent } }

    init() throws {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 64 << 20
        ws.setClientRequestHandler(queue) { protocols, _ in .init(status: .accept, subprotocol: protocols.first) }
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            self.connections.append(c)
            c.start(queue: self.queue)
            self.receive(c)
        }
    }

    func start() async -> Int {
        await withCheckedContinuation { done in
            listener.stateUpdateHandler = { [listener] state in
                guard case .ready = state else { return }
                listener.stateUpdateHandler = nil
                done.resume(returning: Int(listener.port?.rawValue ?? 0))
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.sync {
            listener.cancel()
            for c in connections { c.cancel() }
            connections = []
        }
    }

    /// Closes every connection with `code`.
    func close(code: UInt16, reason: String = "") {
        queue.sync {
            for c in connections {
                let meta = NWProtocolWebSocket.Metadata(opcode: .close)
                meta.closeCode = .privateCode(code)
                c.send(content: Data(reason.utf8), contentContext: .init(identifier: "close", metadata: [meta]), completion: .idempotent)
            }
        }
    }

    /// The message that asks for `bytes` bytes, in messages of 32 KiB.
    static func flood(_ bytes: Int) -> Data { Data("flood \(bytes)".utf8) }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if meta?.opcode == .close {
                var code = 1005
                switch meta?.closeCode {
                case .protocolCode(let p): code = Int(p.rawValue)
                case .applicationCode(let a), .privateCode(let a): code = Int(a)
                default: break
                }
                self._ends.append(.closed(code))
                return c.cancel()
            }
            guard error == nil, let meta else {
                self._ends.append(.vanished)
                return c.cancel()
            }
            let data = data ?? Data()
            self._bytes += data.count
            if data.count == 17, data.first == 1 {
                self.send(self.welcome, on: c)
            } else if data.count == 25, data.first == 2 {
                self._resumes.append(data.suffix(8).enumerated().reduce(0) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) })
                self.send(self.welcome, on: c)
            } else if data.starts(with: Data("flood ".utf8)), let n = Int(String(decoding: data.dropFirst(6), as: UTF8.self)) {
                self.flood(n, on: c)
            } else {
                self.send(data, meta.opcode, on: c)
            }
            self.receive(c)
        }
    }

    private var welcome: Data { Data([0x81] + Self.token + [UInt8](repeating: 0, count: 15)) }

    private func send(_ data: Data, _ opcode: NWProtocolWebSocket.Opcode = .binary, on c: NWConnection, then: (@Sendable () -> Void)? = nil) {
        let context = NWConnection.ContentContext(identifier: "data", metadata: [NWProtocolWebSocket.Metadata(opcode: opcode)])
        c.send(content: data, contentContext: context, completion: .contentProcessed { error in if error == nil { then?() } })
    }

    private func flood(_ left: Int, on c: NWConnection) {
        guard left > 0 else { return }
        let n = min(left, 32_768)
        send(Data(repeating: 0x66, count: n), on: c) { [weak self] in
            self?._sent += n
            self?.flood(left - n, on: c)
        }
    }
}
