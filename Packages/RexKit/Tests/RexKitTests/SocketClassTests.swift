import CryptoKit
import Network
import XCTest
@testable import RexKit

/// The sockets of panes loaded ahead on a slow link give way (`SocketClass.background`), and nothing else about them differs.
@MainActor
final class SocketClassTests: XCTestCase {
    /// Drops a socket that is still waited for after 20 s: whoever waits then gets its error, so no test stands still.
    private func bounded(_ socket: URLSessionStreamSocket, _ kind: SocketClass) -> Task<Void, Never> {
        Task {
            guard (try? await Task.sleep(for: .seconds(20))) != nil else { return }
            XCTFail("\(kind): the socket was still waited for after 20 s")
            socket.abort()
        }
    }

    private func pane(slow: Bool, _ link: FakeLink, _ sink: StreamFenceTests.Sink) -> TerminalStream {
        let (s, _) = makeStream(link: link, sink: sink)
        s.control.pathChanged(satisfied: true, expensive: slow, interfaceChanged: false)
        XCTAssertEqual(s.control.linkIsSlow, slow)
        return s
    }

    func testOnlyAPaneNobodyHasSeenGivesWayAndOnlyOnASlowLink() async {
        for (slow, seen, expected) in [(true, false, SocketClass.background), (true, true, .normal), (false, false, .normal)] {
            let link = FakeLink(), sink = StreamFenceTests.Sink(), s = pane(slow: slow, link, sink)
            var heard: [SocketClass] = []
            s.onDial = { heard.append($0) }
            if seen { s.start() } else { s.startUnseen() }
            let live = await eventually { sink.statuses.last == .live }
            XCTAssertTrue(live)
            XCTAssertEqual(link.classes, [expected], "slow \(slow), seen \(seen)")
            XCTAssertEqual(heard, link.classes)
            s.stop()
        }
    }

    /// The socket stays. The next one is a pane's like any other.
    func testAPaneThatIsShownKeepsItsSocketAndOpensTheNextAsUsual() async {
        let link = FakeLink(), sink = StreamFenceTests.Sink(), s = pane(slow: true, link, sink)
        defer { s.stop() }
        s.startUnseen()
        let live = await eventually { sink.statuses.last == .live }
        XCTAssertTrue(live)
        s.firstShown()
        await settle()
        XCTAssertEqual(link.classes, [.background])
        s.restart()
        let again = await eventually { link.classes.count == 2 }
        XCTAssertTrue(again)
        XCTAssertEqual(link.classes.last, .normal)
    }

    func testTheClassCanBeTakenBack() async {
        let link = FakeLink(), sink = StreamFenceTests.Sink(), s = pane(slow: true, link, sink)
        defer { s.stop() }
        s.aheadClass = .normal
        s.startUnseen()
        let live = await eventually { sink.statuses.last == .live }
        XCTAssertTrue(live)
        XCTAssertEqual(link.classes, [.normal])
    }

    /// Without that the system lets it take the whole line, and a key finds the queue.
    func testTheControlConnectionSpeaksBesideABackgroundLoadUntilThePaneIsShown() async {
        for (background, shown) in [(true, false), (true, true), (false, false)] {
            let link = FakeLink(), sink = StreamFenceTests.Sink(), s = pane(slow: true, link, sink)
            var waits: [CheckedContinuation<Void, Never>] = [], asked: [Duration] = [], probes = 0
            s.besideSleep = { time in
                asked.append(time)
                await withCheckedContinuation { waits.append($0) }
            }
            link.onProbe = { probes += 1; return .answered }
            if !background { s.aheadClass = .normal }
            // No ticket comes, so the history stays to come.
            link.held = ["data.connect"]
            s.startUnseen()
            let dialled = await eventually { link.classes.count == 1 }
            XCTAssertTrue(dialled)
            await settle()
            XCTAssertEqual(asked, background ? [.milliseconds(1500)] : [])
            guard background else { s.stop(); continue }
            guard !waits.isEmpty else { s.stop(); return XCTFail("nothing waits to ping") }
            waits.removeFirst().resume()
            let spoke = await eventually { probes == 1 && waits.count == 1 }
            XCTAssertTrue(spoke, "it goes on for as long as the history takes")
            if shown { s.firstShown() } else { s.stop() }
            for wait in waits { wait.resume() }
            waits = []
            await settle()
            XCTAssertEqual(probes, 1)
            XCTAssertTrue(waits.isEmpty)
            s.stop()
        }
    }

    /// The system keeps the normal one's request with the headers it adds itself and its own spelling of the scheme, so
    /// those are compared where they count, at the server (`testTheServerSeesTheSameHandshakeAndTheSocketWorksTheSame`).
    func testTheRequestDiffersInNothingButItsClass() throws {
        let transport = try XCTUnwrap(URLSessionTransport(address: "http://127.0.0.1:9"))
        defer { transport.finish(closing: nil) }
        let requests = try [SocketClass.normal, .background].map { kind in
            let socket = try XCTUnwrap(transport.dataSocket("rex.data.terminal.v1", of: kind) as? URLSessionStreamSocket)
            defer { socket.abort() }
            XCTAssertEqual(socket.task.maximumMessageSize, 1 << 20)
            return try XCTUnwrap(socket.task.originalRequest)
        }
        XCTAssertEqual(requests.map(\.networkServiceType), [.default, .background])
        XCTAssertEqual(requests[0].url?.path, requests[1].url?.path)
        XCTAssertEqual(requests[0].httpMethod, requests[1].httpMethod)
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") },
                       ["rex.data.terminal.v1", "rex.data.terminal.v1"])
        XCTAssertEqual(requests[0].timeoutInterval, requests[1].timeoutInterval)
        XCTAssertEqual(requests[0].cachePolicy, requests[1].cachePolicy)
    }

    /// What the server reads, byte for byte but for the key, which is random. Then a message of the largest size, a ping,
    /// one that is too large, and a close.
    func testTheServerSeesTheSameHandshakeAndTheSocketWorksTheSame() async throws {
        let server = try RawSocketServer()
        defer { server.stop() }
        let port = try await server.start()
        let transport = try XCTUnwrap(URLSessionTransport(address: "http://127.0.0.1:\(port)"))
        defer { transport.finish(closing: nil) }
        var heads: [[String]] = []
        for kind in [SocketClass.normal, .background] {
            let socket = try XCTUnwrap(transport.dataSocket("rex.data.terminal.v1", of: kind) as? URLSessionStreamSocket)
            let limit = bounded(socket, kind)
            defer { limit.cancel() }
            try await socket.send(Data([1, 2, 3]))
            let came = await eventually { server.messages == [[1, 2, 3]] }
            XCTAssertTrue(came, "\(kind)")
            XCTAssertEqual((socket.task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Sec-WebSocket-Protocol"), "rex.data.terminal.v1")
            server.send(count: 1 << 20)
            let largest = try await socket.receive()
            XCTAssertEqual(largest?.count, 1 << 20, "\(kind)")
            // As a stream does: a pong is read only while a receive waits.
            let next = Task { try await socket.receive() }
            try await socket.ping()
            XCTAssertEqual(server.pings, 1, "\(kind)")
            socket.close()
            let closed = await eventually { server.closedWith == 1000 }
            XCTAssertTrue(closed, "\(kind)")
            _ = await next.result
            heads.append(server.takeHead().filter { !$0.hasPrefix("Sec-WebSocket-Key:") })

            let other = try XCTUnwrap(transport.dataSocket("rex.data.terminal.v1", of: kind) as? URLSessionStreamSocket)
            let otherLimit = bounded(other, kind)
            defer { otherLimit.cancel() }
            try await other.send(Data([1]))
            server.send(count: 1 << 20 + 1)
            do {
                _ = try await other.receive()
                XCTFail("\(kind): more than the largest message came through")
            } catch {}
            other.abort()
            _ = server.takeHead()
        }
        XCTAssertEqual(heads[0], heads[1])
        XCTAssertEqual(heads[1].filter { $0.lowercased().hasPrefix("sec-websocket-protocol:") }, ["Sec-WebSocket-Protocol: rex.data.terminal.v1"])
    }

    /// Rex's answer is checked as before: a server that picks another subprotocol, or none, gets no stream.
    func testAnotherSubprotocolInTheAnswerEndsBothAlike() async throws {
        for answer in ["rex.other.v1", nil] {
            let server = try RawSocketServer(answers: answer)
            defer { server.stop() }
            let port = try await server.start()
            let transport = try XCTUnwrap(URLSessionTransport(address: "http://127.0.0.1:\(port)"))
            defer { transport.finish(closing: nil) }
            var outcomes: [String] = []
            for kind in [SocketClass.normal, .background] {
                let socket = try XCTUnwrap(transport.dataSocket("rex.data.terminal.v1", of: kind) as? URLSessionStreamSocket)
                // Opened, failed, or neither: then the handshake's deadline ends it.
                _ = await eventually { socket.opened != nil || socket.task.state == .completed }
                outcomes.append("opened \(socket.opened != nil), state \(socket.task.state.rawValue), code \((socket.task.error as? URLError)?.code.rawValue ?? 0)")
                socket.abort()
            }
            print("SUBPROTOCOL \(answer ?? "none"): \(outcomes)")
            XCTAssertEqual(outcomes[0], outcomes[1], "answer \(answer ?? "none")")
        }
    }
}

/// A WebSocket server on the loopback address that keeps what a client's handshake said, as it came.
private final class RawSocketServer: @unchecked Sendable {
    // `@unchecked`: every stored property is read and written on `queue`.
    private let queue = DispatchQueue(label: "test.raw-socket")
    private let listener: NWListener
    private let answers: String?
    private var connection: NWConnection?
    private var buffer: [UInt8] = []
    private var head: [String]?
    private var got: [[UInt8]] = []
    private var pinged = 0
    private var code: Int?

    init(answers: String? = "rex.data.terminal.v1") throws {
        self.answers = answers
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            self.connection = c
            (self.buffer, self.head, self.got, self.pinged, self.code) = ([], nil, [], 0, nil)
            c.start(queue: self.queue)
            self.read(c)
        }
    }

    func start() async throws -> UInt16 { try await listener.listen(on: queue) }
    func stop() {
        queue.sync {
            listener.cancel()
            connection?.cancel()
        }
    }

    var messages: [[UInt8]] { queue.sync { got } }
    var pings: Int { queue.sync { pinged } }
    var closedWith: Int? { queue.sync { code } }
    func takeHead() -> [String] { queue.sync { head ?? [] } }
    func send(count: Int) { queue.sync { frame(2, [UInt8](repeating: 7, count: count)) } }

    private func read(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, c === self.connection else { return }
            self.buffer += data ?? Data()
            self.take()
            if !isComplete, error == nil { self.read(c) }
        }
    }

    private func take() {
        if head == nil {
            guard let end = buffer.firstRange(of: Array("\r\n\r\n".utf8)) else { return }
            let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            head = lines
            buffer.removeFirst(end.upperBound)
            let key = lines.first { $0.hasPrefix("Sec-WebSocket-Key: ") }?.dropFirst(19) ?? ""
            let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            let chosen = answers.map { "Sec-WebSocket-Protocol: \($0)\r\n" } ?? ""
            connection?.send(content: Data(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: \(accept)\r\n\(chosen)\r\n").utf8), completion: .idempotent)
        }
        // A client's frames are masked, and all of these are short.
        while buffer.count >= 6, buffer.count >= 6 + Int(buffer[1] & 127) {
            let op = buffer[0] & 15, count = Int(buffer[1] & 127), mask = Array(buffer[2..<6])
            let body = (0..<count).map { buffer[6 + $0] ^ mask[$0 % 4] }
            buffer.removeFirst(6 + count)
            switch op {
            case 8:
                code = count >= 2 ? Int(body[0]) << 8 | Int(body[1]) : 0
                frame(8, body)
            case 9:
                pinged += 1
                frame(10, body)
            default: got.append(body)
            }
        }
    }

    private func frame(_ op: UInt8, _ body: [UInt8]) {
        var out: [UInt8] = [0x80 | op]
        switch body.count {
        case ..<126: out.append(UInt8(body.count))
        case ..<65536: out += [126, UInt8(body.count >> 8), UInt8(body.count & 255)]
        default: out.append(127); out += (0..<8).map { UInt8(body.count >> (8 * (7 - $0)) & 255) }
        }
        connection?.send(content: Data(out + body), completion: .idempotent)
    }
}
