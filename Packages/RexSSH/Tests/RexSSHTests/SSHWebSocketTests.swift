import CryptoKit
import XCTest
@testable import RexKit
@testable import RexSSH

/// One socket over an SSH channel: that it does what a `URLSessionWebSocketTask` does, and what it
/// makes of a server that doesn't keep to the rules.
final class SSHWebSocketTests: XCTestCase {
    private var rig: Rig!
    private var data: FakeDataServer!
    private var dataSocket: TestSSHServer.Socket!

    override func setUp() async throws {
        rig = try await Rig()
        data = try FakeDataServer()
        dataSocket = .port(await data.start())
        rig.server.answer(with: dataSocket)
    }

    override func tearDown() async throws {
        rig.server.stop()
        data.stop()
    }

    // MARK: As URLSession's

    func testMessagesGoBothWaysWholeAndInOrder() async throws {
        let s = rig.socket()
        // Sent before anything is open; and sizes around each length field and the SSH packet.
        let sizes = [0, 1, 125, 126, 65_535, 65_536, 32_768, 300_000, 1 << 20]
        let messages = sizes.map { n in Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31) }) }
        try await within(20) {
            async let sending: Void = { for m in messages { try await s.send(m) } }()
            for m in messages {
                let got = try await s.receive()
                XCTAssertEqual(got, m)
            }
            try await sending
            try await s.ping()
        }
        s.close()
    }

    func testTextComesBackAsText() async throws {
        let link = rig.link()
        let s = SSHWebSocket(link: link, path: "api/control", subprotocol: "rex.control.v1", ownsLink: true)
        XCTAssertEqual(s.state, .suspended)
        s.resume()
        XCTAssertEqual(s.state, .running)
        s.send(.string("héllo ✓")) { _ in }
        let text: String = try await within(10) {
            try await withCheckedThrowingContinuation { c in
                s.receive { r in c.resume(with: r.map { if case .string(let t) = $0 { t } else { "" } }) }
            }
        }
        XCTAssertEqual(text, "héllo ✓")
        XCTAssertEqual((s.response as? HTTPURLResponse)?.statusCode, 101)
        XCTAssertEqual(s.closeCode, .invalid)
        s.cancel()
        await until { s.state == .completed }
    }

    /// Rex keeps a stream whose connection went away without a close, and ends one that was
    /// closed with 1000. A pane's RESUME hangs on the difference.
    func testAbortLeavesTheStreamAndCloseEndsIt() async throws {
        let hello = Data([0x01] + [UInt8](repeating: 1, count: 16))
        for (leave, end) in [({ (s: SSHDataSocket) in s.abort() }, FakeDataServer.End.vanished),
                             ({ (s: SSHDataSocket) in s.close() }, .closed(1000))] {
            let s = rig.socket()
            try await within(10) {
                try await s.send(hello)
                _ = try DataFrame.welcome([UInt8](try await s.receive() ?? Data()))
            }
            let before = data.ends.count
            leave(s)
            await until { self.data.ends.count > before }
            XCTAssertEqual(data.ends.last, end)
        }
    }

    /// What waits is told at once, and a socket that is over says so.
    func testAWaitingReceiveAndPingEndWithTheSocket() async throws {
        let s = rig.socket()
        try await within(10) { try await s.ping() }
        let waiting = Task { try await s.receive() }
        try await Task.sleep(for: .milliseconds(50))
        s.abort()
        for body in [{ _ = try await waiting.value }, { _ = try await s.receive() }, { try await s.ping() },
                     { try await s.send(Data([1])) }] as [@Sendable () async throws -> Void] {
            let error = await failure(within: 2, body)
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
        }
    }

    /// The code and the reason are there by the time the receive fails, as `RexControl` and the
    /// relay read them then.
    func testTheServersCloseCodeIsThereWhenTheReceiveFails() async throws {
        let s = rig.socket()
        try await within(10) { try await s.ping() }
        data.close(code: 4006, reason: "not yours")
        let error = await failure { _ = try await s.receive() }
        XCTAssertEqual((error as NSError?)?.code, Int(ENOTCONN))
        XCTAssertEqual(s.closeCode, 4006)
    }

    /// A terminal nobody reads holds the computer back instead of filling the phone's memory.
    func testAFloodNobodyReadsStopsAtTheComputer() async throws {
        let s = rig.socket()
        try await within(10) { try await s.send(FakeDataServer.flood(64 << 20)) }
        var last = -1
        await until(20) {
            let now = self.data.sent
            defer { last = now }
            try? await Task.sleep(for: .milliseconds(500))
            return now > 0 && now == last
        }
        // What waits here, in the channel's window and in the buffers of two TCP connections on
        // this Mac.
        XCTAssertLessThan(data.sent, 16 << 20)
        // And it goes on, whole, once it is read.
        try await within(60) {
            var got = 0
            while got < 64 << 20 { got += try await s.receive()?.count ?? 0 }
        }
        s.abort()
    }

    /// One pane's flood that nobody reads doesn't stop the others.
    func testAStuckSocketDoesNotStopItsNeighbour() async throws {
        let link = rig.link()
        let stuck = rig.socket(on: link), other = rig.socket(on: link)
        try await within(10) { try await stuck.send(FakeDataServer.flood(64 << 20)) }
        try await Task.sleep(for: .milliseconds(500))
        try await within(5) {
            try await other.send(Data("key".utf8))
            let back = try await other.receive()
            XCTAssertEqual(back, Data("key".utf8))
        }
        link.close()
        for s in [stuck, other] {
            let error = await failure { while true { _ = try await s.receive() } }
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }
    }

    /// A pane's pong counts when what came before it was used: a plain one passes the messages
    /// that nobody has read yet, and this one doesn't.
    func testAPongBehindMessagesWaitsUntilTheyWereUsed() async throws {
        let link = rig.link()
        let socket = SSHWebSocket(link: link, path: "api/data", subprotocol: "rex.data.terminal.v1", ownsLink: true)
        socket.resume()
        let s = SSHDataSocket(socket)
        // How many messages each held pong still has before it.
        let held: @Sendable () async throws -> [Int] = { try await link.loop.submit { socket.heldPongs.map(\.unread) }.get() }
        try await within(10) {
            for i in 1...2 { try await s.send(Data([UInt8(i)])) }
            // Its pong comes after everything the server sent before it, and passes it here.
            try await s.ping()
        }
        let ping = Task { try await s.pingBehindMessages() }
        await until { (try? await held()) == [2] }
        for i in 1...2 {
            let got = try await within(10) { try await s.receive() }
            XCTAssertEqual(got, Data([UInt8(i)]))
            // The last message was taken and may not be used yet.
            let left = try await held()
            XCTAssertEqual(left, [2 - i])
        }
        let third = Task { try await s.receive() }
        try await within(10) { try await ping.value }
        // With a `receive` waiting there is nothing to wait for.
        try await within(10) { try await s.pingBehindMessages() }
        try await s.send(Data([3]))
        let last = try await within(10) { try await third.value }
        XCTAssertEqual(last, Data([3]))

        // One that is held ends with the socket.
        let cut = Task { try await s.pingBehindMessages() }
        await until { (try? await held()) == [0] }
        s.abort()
        let error = await failure(within: 2) { try await cut.value }
        XCTAssertEqual((error as? URLError)?.code, .cancelled)
    }

    // MARK: What was sent, and how it ended

    /// The upgrade is right, and then the server reads nothing more.
    private func deafSocket(on link: SSHLink) async throws -> SSHWebSocket {
        rig.server.answer(with: after(Data([0x82, 1, 7]), then: .readsNoMore))
        let s = SSHWebSocket(link: link, path: "api/data", subprotocol: "rex.data.terminal.v1", ownsLink: false)
        s.resume()
        _ = try await within(10) { try await SSHDataSocket(s).receive() }
        return s
    }

    private static func outcome(of s: SSHWebSocket, _ bytes: Int) async -> (any Error)? {
        await withCheckedContinuation { c in s.send(.data(Data(count: bytes))) { c.resume(returning: $0) } }
    }

    /// A message that was on its way when the connection went may have arrived. One that was
    /// never handed to the connection has not.
    func testASendThatWasOnItsWayIsNotCalledUnsent() async throws {
        let link = rig.link()
        let s = try await deafSocket(on: link)
        // More than the server's window takes.
        async let out = Self.outcome(of: s, 32 << 20)
        try await Task.sleep(for: .milliseconds(300))
        rig.server.dropAll()
        let error = await out
        XCTAssertEqual(((error as? SendFateUnknown)?.reason as? URLError)?.code, .networkConnectionLost, "\(String(describing: error))")
        let after = await Self.outcome(of: s, 1)
        XCTAssertNotNil(after)
        XCTAssertFalse(after is SendFateUnknown, "it never left")

        let never = SSHWebSocket(link: rig.link(), path: "x", subprotocol: "y", ownsLink: true)
        async let waiting = Self.outcome(of: never, 1)
        try await Task.sleep(for: .milliseconds(50))
        never.cancel()
        let before = await waiting
        XCTAssertEqual((before as? URLError)?.code, .cancelled)
    }

    /// The computer stopped reading in the middle of an upload that is then called off. The other
    /// sockets keep the connection, so nothing but the socket itself can tell the sender.
    func testCallingOffAStuckUploadEndsItsSend() async throws {
        let link = rig.link()
        for leave in [{ $0.cancel() }, { $0.cancel(with: .normalClosure, reason: nil) }] as [(SSHWebSocket) -> Void] {
            let s = try await deafSocket(on: link)
            let data = SSHDataSocket(s)
            let upload = Task { try await data.send(Data(count: 32 << 20)) }
            try await Task.sleep(for: .milliseconds(300))
            leave(s)
            let error = await failure(within: 5) { try await upload.value }
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
        }
        // The connection stands.
        rig.server.answer(with: dataSocket)
        let other = rig.socket(on: link)
        try await within(5) { try await other.ping() }
        link.close()
    }

    /// "Nothing more comes" ends the socket after what came before it, also when the computer
    /// never closes the channel.
    func testTheEndOfTheComputersSideEndsTheSocket() async throws {
        rig.server.answer(with: after(Data([0x82, 1, 7]), then: .endsItsSide))
        let s = rig.socket()
        let first = try await within(5) { try await s.receive() }
        XCTAssertEqual(first, Data([7]))
        let error = await failure(within: 5) { _ = try await s.receive() }
        XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
    }

    // MARK: Hostile bytes

    /// The server's side of the upgrade, right, then `frames`.
    private func after(_ frames: Data, accept: ((String) -> String)? = nil, extra: String = "",
                       then: TestSSHServer.Then = .nothing) -> TestSSHServer.Socket {
        let transform = accept.map { UncheckedBox($0) }
        return .script({ got in
            let text = String(decoding: got, as: UTF8.self)
            guard text.hasSuffix("\r\n\r\n"), let r = text.range(of: "Sec-WebSocket-Key: ") else { return nil }
            let key = String(text[r.upperBound...].prefix { !$0.isNewline })
            var proof = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            if let transform { proof = transform.value(proof) }
            return Data("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: \(proof)\r\n\(extra)\r\n".utf8) + frames
        }, then: then)
    }

    private struct UncheckedBox<T>: @unchecked Sendable {   // read only
        let value: T
        init(_ v: T) { value = v }
    }

    private func ends(_ socket: TestSSHServer.Socket, limit: Int = 1 << 20) async -> (any Error)? {
        rig.server.answer(with: socket)
        let s = rig.socket(limit: limit)
        return await failure(within: 5) { while true { _ = try await s.receive() } }
    }

    /// The first message may come in one piece with the answer to the upgrade.
    func testAMessageRightBehindTheUpgradeIsNotLost() async throws {
        rig.server.answer(with: after(Data([0x82, 3]) + Data("abc".utf8) + Data([0x02, 1]) + Data("d".utf8) + Data([0x80, 1]) + Data("e".utf8)))
        let s = rig.socket()
        let got = try await within(5) { [try await s.receive(), try await s.receive()] }
        XCTAssertEqual(got, [Data("abc".utf8), Data("de".utf8)], "the second one in two fragments")
        s.abort()
    }

    func testFramesThatBreakTheRulesEndTheSocket() async {
        let broken: [(String, [UInt8])] = [
            ("masked by the server", [0x82, 0x81, 0, 0, 0, 0, 1]),
            ("a reserved bit", [0xC2, 1, 1]),
            ("masked in its first fragment", [0x02, 0x81, 0, 0, 0, 0, 1, 0x80, 0]),
            ("masked in a later fragment", [0x02, 1, 1, 0x80, 0x81, 0, 0, 0, 0, 1]),
            ("a reserved bit in the first fragment", [0x42, 1, 1, 0x80, 0]),
            ("a reserved bit in a later fragment", [0x02, 1, 1, 0x90, 1, 1]),
            ("an unknown opcode", [0x83, 1, 1]),
            ("text that is no UTF-8", [0x81, 2, 0xFF, 0xFE]),
            ("a continuation of nothing", [0x80, 1, 1]),
            ("a message inside another", [0x02, 1, 1, 0x82, 1, 1]),
            ("a ping in fragments", [0x09, 1, 1]),
        ]
        for (what, frame) in broken {
            let error = await ends(after(Data(frame)))
            guard case .protocolBroken(let why) = error as? SSHFailure, !why.contains("Upgrade") else { XCTFail("\(what): \(String(describing: error))"); continue }
        }
    }

    /// Refused by its header: nothing of the message is waited for or kept. In fragments, at the
    /// one that passes the limit.
    func testAMessageOverTheLimitEndsTheSocket() async {
        let whole = Data([0x82, 127, 0, 0, 0, 1, 0, 0, 0, 0])   // 4 GiB, says its header
        let pieces = Data([0x02, 126, 0x03, 0xE8]) + Data(count: 1000) + Data([0x80, 126, 0x03, 0xE8]) + Data(count: 1000)
        for frames in [whole, pieces] {
            let error = await ends(after(frames), limit: 1500) as NSError?
            XCTAssertEqual(error?.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(error?.code, Int(EMSGSIZE))
        }
    }

    func testAnAnswerThatIsNoUpgradeEndsTheSocketWithItsStatus() async {
        rig.server.answer(with: .script { got in
            got.suffix(4) == Data("\r\n\r\n".utf8) ? Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 2\r\n\r\nno".utf8) : nil
        })
        let s = SSHWebSocket(link: rig.link(), path: "api/control", subprotocol: "rex.control.v1", ownsLink: true)
        s.resume()
        let error = await failure(within: 5) {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, any Error>) in
                s.receive { c.resume(with: $0.map { _ in }) }
            }
        }
        XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
        XCTAssertEqual((s.response as? HTTPURLResponse)?.statusCode, 403)
    }

    func testAnUpgradeThatWasNotAskedForEndsTheSocket() async {
        for socket in [after(Data(), accept: { _ in "bm90IHRoZSBwcm9vZg==" }),
                       after(Data(), extra: "Sec-WebSocket-Protocol: rex.control.v1\r\n"),
                       after(Data(), extra: "Sec-WebSocket-Extensions: permessage-deflate\r\n")] {
            let error = await ends(socket)
            XCTAssertEqual((error as? URLError)?.code, .badServerResponse)
        }
    }

    func testAnEndlessAnswerEndsTheSocket() async {
        for start in ["HTTP/1.1 200 ", "HTTP/1.1 101 OK\r\nX: ", "garbage"] {
            let error = await ends(.script { _ in Data(start.utf8) + Data(repeating: 0x61, count: 200_000) })
            XCTAssertNotNil(error, start)
        }
    }

    /// Pings we didn't ask for are answered, never more than the channel takes, and pongs we
    /// didn't ask for count for nothing.
    func testAFloodOfPingsIsHarmlessAndAStrayPongAnswersNothing() async throws {
        var frames = Data([0x8A, 8, 0, 0, 0, 0, 0, 0, 0, 99])
        for _ in 0..<50_000 { frames += Data([0x89, 4, 1, 2, 3, 4]) }
        frames += Data([0x82, 1, 42])
        rig.server.answer(with: after(frames))
        let s = rig.socket()
        let ping = Task { try await s.ping() }
        let got = try await within(10) { try await s.receive() }
        XCTAssertEqual(got, Data([42]))
        s.abort()
        let error = await failure { try await ping.value }
        XCTAssertEqual((error as? URLError)?.code, .cancelled, "a stray pong is no answer")
    }
}
