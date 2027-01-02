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

    /// The same of a message whose first part is here: its pong came between two fragments. Told
    /// then, it would let input go to a screen that is about to change.
    func testAPongBetweenTheFragmentsOfAMessageWaitsForIt() async throws {
        let wire = Wire.frame(2, Data("ab".utf8), fin: false) + Wire.pong(1) + Wire.frame(0, Data("c".utf8))
        // Fragments may be empty, the first one too.
        let hollow = Wire.frame(2, Data(), fin: false) + Wire.pong(1) + Wire.frame(0, Data(), fin: false) + Wire.frame(0, Data("abc".utf8))
        // Nobody reads yet, or somebody waits for the message already.
        for (wire, waits) in [(wire, false), (wire, true), (hollow, false), (hollow, true)] {
            rig.server.answer(with: after(wire))
            let link = rig.link()
            let socket = SSHWebSocket(link: link, path: "api/data", subprotocol: "rex.data.terminal.v1", ownsLink: true)
            let s = SSHDataSocket(socket)
            let told = Told()
            socket.sendPing(behindMessages: true) { _ in told.add("pong") }
            if waits { socket.receive { _ in told.add("message") } }
            socket.resume()
            if waits { await until { !told.all.isEmpty } } else { await until { (try? await link.loop.submit { socket.heldPongs.count }.get()) == 1 } }
            if !waits { socket.receive { _ in told.add("message") } }
            // What is on the loop by now has run.
            try await link.loop.submit {}.get()
            XCTAssertEqual(told.all, ["message"], "a receive that waits: \(waits)")
            let next = Task { try await s.receive() }
            await until { told.all == ["message", "pong"] }
            s.abort()
            _ = try? await next.value
        }
    }

    private final class Told: @unchecked Sendable {
        // `@unchecked`: `events` is read and written under `lock`.
        private let lock = NSLock()
        private var events: [String] = []
        var all: [String] { lock.withLock { events } }
        func add(_ e: String) { lock.withLock { events.append(e) } }
    }

    // MARK: Compressed messages

    private static let deflate = "permessage-deflate; client_no_context_takeover; server_no_context_takeover"
    private static let agreed = "Sec-WebSocket-Extensions: \(deflate)\r\n"

    /// Messages of every kind a computer may send, one after the other.
    func testCompressedMessagesArriveAsTheyWere() async throws {
        let text = Data((0..<4000).map { "line \($0) of what a terminal prints\r\n" }.joined().utf8)
        let noise = Data((0..<70_000).map { _ in UInt8.random(in: 0...255) })
        let limit = Data(count: 1 << 20)
        let packed = Wire.deflated(text), cut = packed.count / 3
        // `03 00` is a last block with nothing in it, so what follows it is a second stream.
        let two = Wire.deflated(Data("one, ".utf8), final: true).dropLast() + Wire.deflated(Data("two".utf8))
        let cases: [(String, Data, Data)] = [
            ("whole", Wire.frame(2, packed, rsv1: true), text),
            ("in fragments with a ping and a pong between", Wire.frame(2, packed.prefix(cut), fin: false, rsv1: true) + Wire.frame(9, Data([1])) + Wire.frame(0, packed[cut..<2 * cut], fin: false)
                + Wire.pong(99) + Wire.frame(0, packed.dropFirst(2 * cut)), text),
            ("plain between compressed ones", Wire.frame(2, text), text),
            ("bytes that don't get smaller", Wire.frame(2, Wire.deflated(noise), rsv1: true), noise),
            ("a last block that says so", Wire.frame(2, Wire.deflated(text, final: true), rsv1: true), text),
            ("blocks after a last one", Wire.frame(2, two, rsv1: true), Data("one, two".utf8)),
            // As RFC 7692 prints them (§7.2.3.1, §7.2.3.4, §7.2.3.5).
            ("the RFC's Hello", Wire.frame(2, Data([0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00]), rsv1: true), Data("Hello".utf8)),
            ("the RFC's last block", Wire.frame(2, Data([0xF3, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00, 0x00]), rsv1: true), Data("Hello".utf8)),
            ("the RFC's two blocks", Wire.frame(2, Data([0xF2, 0x48, 0x05, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xCA, 0xC9, 0xC9, 0x07, 0x00]), rsv1: true), Data("Hello".utf8)),
            ("empty", Wire.frame(2, Wire.deflated(Data()), rsv1: true), Data()),
            ("empty, with a last block", Wire.frame(2, Wire.deflated(Data(), final: true), rsv1: true), Data()),
            ("in fragments of which some are empty", Wire.frame(2, Data(), fin: false, rsv1: true) + Wire.frame(0, packed.prefix(cut), fin: false) + Wire.frame(0, Data(), fin: false)
                + Wire.frame(0, packed.dropFirst(cut)), text),
            ("empty in fragments", Wire.frame(2, Data([0]), fin: false, rsv1: true) + Wire.frame(0, Data()), Data()),
            ("as large as the limit", Wire.frame(2, Wire.deflated(limit), rsv1: true), limit),
        ]
        rig.server.answer(with: after(cases.reduce(Data()) { $0 + $1.1 }, extra: Self.agreed))
        let s = rig.socket()
        for (what, _, message) in cases {
            let got = try await within(5) { try await s.receive() }
            XCTAssertEqual(got, message, what)
        }
        s.abort()
    }

    /// Text, and the offer in the socket's request.
    func testTheOfferIsMadeAndTextIsInflated() async throws {
        let asked = Told()
        let text = "{\"type\": \"héllo\"}"
        guard case .script(let answer, _) = after(Wire.frame(1, Wire.deflated(Data(text.utf8)), rsv1: true), extra: Self.agreed) else { return }
        rig.server.answer(with: .script { got in
            guard let out = answer(got) else { return nil }
            asked.add(String(decoding: got, as: UTF8.self))
            return out
        })
        let link = rig.link()
        let s = SSHWebSocket(link: link, path: "api/control", subprotocol: "rex.control.v1", ownsLink: true)
        s.resume()
        let got: String = try await within(5) {
            try await withCheckedThrowingContinuation { c in
                s.receive { r in
                    XCTAssertFalse(Thread.isMainThread)
                    c.resume(with: r.map { if case .string(let t) = $0 { t } else { "" } })
                }
            }
        }
        XCTAssertEqual(got, text)
        XCTAssertTrue(asked.all.first?.contains("\r\n\(Self.agreed)") == true, "\(asked.all)")
        s.cancel()
    }

    /// Once compression is agreed too: the hello holds the reconnect token.
    func testNothingWeSendIsCompressedAfterTheAgreement() async throws {
        let hello = "{\"type\": \"hello\", \"reconnect_token\": \"\(String(repeating: "t", count: 400))\"}", echo = Data(repeating: 7, count: 100_000)
        let heard = Heard()
        rig.server.answer(with: after(Wire.frame(2, Wire.deflated(Data([1])), rsv1: true), extra: Self.agreed, then: .hears { got in
            heard.bytes = got
            return nil
        }))
        let socket = SSHWebSocket(link: rig.link(), path: "api/control", subprotocol: "rex.control.v1", ownsLink: true)
        // One that waits for the agreement, and one that is sent after it.
        socket.send(.string(hello)) { _ in }
        socket.resume()
        let s = SSHDataSocket(socket)
        let got = try await within(5) { try await s.receive() }
        XCTAssertEqual(got, Data([1]))
        try await within(5) { try await s.send(echo) }
        await until { Wire.sent(heard.bytes).count == 2 }
        let frames = Wire.sent(heard.bytes)
        XCTAssertEqual(frames.map(\.first), [0x81, 0x82], "text and binary, whole, with no reserved bit")
        XCTAssertEqual(frames.map(\.payload), [Data(hello.utf8), echo])
        s.abort()
    }

    private final class Heard: @unchecked Sendable {
        // `@unchecked`: `all` is read and written under `lock`.
        private let lock = NSLock()
        private var all = Data()
        var bytes: Data { get { lock.withLock { all } } set { lock.withLock { all = newValue } } }
    }

    func testOnlyTheOfferedCompressionIsTaken() async {
        for answer in ["permessage-deflate; server_no_context_takeover; client_no_context_takeover",
                       "permessage-deflate;client_no_context_takeover;server_no_context_takeover",
                       // The server's own promise is what matters: we compress nothing.
                       "permessage-deflate; server_no_context_takeover",
                       Self.deflate + "; server_max_window_bits=8", Self.deflate + "; server_max_window_bits=\"15\""] {
            let error = await ends(after(Data([0x88, 2, 0x03, 0xE8]), extra: "Sec-WebSocket-Extensions: \(answer)\r\n"))
            XCTAssertEqual((error as NSError?)?.code, Int(ENOTCONN), answer)
        }
        for answer in ["", "permessage-deflate", "permessage-deflate; client_no_context_takeover", "x-webkit-deflate-frame",
                       Self.deflate + "; server_max_window_bits", Self.deflate + "; server_max_window_bits=7",
                       Self.deflate + "; server_max_window_bits=16", Self.deflate + "; server_max_window_bits=08", Self.deflate + "; server_max_window_bits=\"9",
                       // Only an offer of it may be answered so (RFC 7692 §7.1.2.2).
                       Self.deflate + "; client_max_window_bits=15", Self.deflate + "; something", Self.deflate + ";", Self.deflate + "; server_no_context_takeover",
                       "permessage-deflate; server_no_context_takeover=1", Self.deflate + ", " + Self.deflate,
                       Self.deflate + "\r\nSec-WebSocket-Extensions: \(Self.deflate)"] {
            let error = await ends(after(Data([0x88, 2, 0x03, 0xE8]), extra: "Sec-WebSocket-Extensions: \(answer)\r\n"))
            XCTAssertEqual((error as? URLError)?.code, .badServerResponse, answer)
        }
    }

    func testCompressedMessagesThatBreakTheRulesEndTheSocket() async {
        let text = Data((0..<2000).map { "line \($0)\r\n" }.joined().utf8)
        let packed = Wire.deflated(text), last = Wire.deflated(text, final: true)
        // One stored block of 8 bytes, of which four are missing: exactly as many as the sender
        // of every message leaves out.
        let stored = Data([0, 8, 0, 0xF7, 0xFF, 1, 2, 3, 4])
        var broken: [(String, Data)] = [
            ("a compressed continuation", Wire.frame(2, packed, fin: false, rsv1: true) + Wire.frame(0, Data(), rsv1: true)),
            ("a compressed continuation of a plain message", Wire.frame(2, Data([1]), fin: false) + Wire.frame(0, packed, rsv1: true)),
            ("a compressed ping", Wire.frame(9, Data([1]), rsv1: true)),
            ("another reserved bit", Data([0xE2, 1, 0])),
            ("no compressed data", Wire.frame(2, Data([0xFF, 0xFF, 0xFF, 0xFF]), rsv1: true)),
            ("no byte at all", Wire.frame(2, Data(), rsv1: true)),
            ("a repeat of nothing", Wire.frame(2, Data([0x02, 0x02, 0x00, 0x00]), rsv1: true)),
            ("a stored block that is cut", Wire.frame(2, stored, rsv1: true)),
            ("bytes behind the end", Wire.frame(2, packed + [0xFF, 0xFF, 0xFF, 0xFF], rsv1: true)),
            ("text that is no UTF-8", Wire.frame(1, Wire.deflated(Data([0xFF, 0xFE])), rsv1: true)),
        ]
        for n in [1, 2, 3, 4, 5, 100, packed.count / 2, packed.count - 1] {
            broken.append(("cut by \(n)", Wire.frame(2, packed.dropLast(n), rsv1: true)))
            broken.append(("with a last block, cut by \(n)", Wire.frame(2, last.dropLast(n), rsv1: true)))
        }
        for (what, frames) in broken {
            let error = await ends(after(frames, extra: Self.agreed))
            guard case .protocolBroken = error as? SSHFailure else { XCTFail("\(what): \(String(describing: error))"); continue }
        }
        // Without the agreement the same frame that is right with it.
        let error = await ends(after(Wire.frame(2, packed, rsv1: true)))
        XCTAssertEqual(error as? SSHFailure, .protocolBroken("frame"))
    }

    /// A pane's stream whose channel ends in the middle of a message. The RESUME counts the bytes of
    /// the whole messages, inflated, and neither the WELCOME nor any of the message that was cut, so
    /// the computer goes on from the right one.
    @MainActor
    func testAStreamResumesWhereItsWholeMessagesEnded() async throws {
        let rex = try FakeRexServer()
        defer { rex.stop() }
        let address = try await rex.start()
        rig.server.answer(with: .port(try XCTUnwrap(URL(string: address)?.port)))
        rex.reply("data.connect", ["ticket": "AAECAwQFBgcICQoLDA0ODw"])
        let control = RexControl(address: "ssh://someone@127.0.0.1", client: ClientInfo(name: "test", version: "0", label: "test"), transport: rig.transport())
        try await control.connect()

        let token = [UInt8](repeating: 9, count: 16)
        // Kept for a minute, with the nonce 77.
        let kept: [UInt8] = [0, 0, 0, 0x60, 0xEA, 0, 0, 77, 0, 0, 0, 0, 0, 0, 0]
        let welcome = Wire.frame(2, Wire.deflated(Data([0x81] + token + kept)), rsv1: true)
        // A snapshot with no more than its two marks, READY and FINISH, then the pane's size.
        let marks: [UInt8] = [1, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        let head = Data("GHOSTSNP".utf8) + Data(marks) + Data("\u{1b}_rex1;77;{\"type\":\"resize\",\"cols\":80,\"rows\":24}\u{1b}\\".utf8)
        let output = Data((0..<3000).map { "line \($0) of what a terminal prints\r\n" }.joined().utf8)
        let all = head + output, ends = [head.count + 1000, 40_000, 70_001]
        var whole = Data(), start = 0
        for end in ends {
            whole += Wire.frame(2, Wire.deflated(all[start..<end]), rsv1: true)
            start = end
        }
        // All that is missing of it is a last fragment with nothing in it.
        let cut = Wire.frame(2, Wire.deflated(all[start..<90_000]), fin: false, rsv1: true)
        let first = welcome + whole + cut, heard = Heard()
        rig.server.answer(with: after(Data(), extra: Self.agreed, then: .hears { got in
            guard let hello = Wire.sent(got).first?.payload else { return nil }
            if hello.first == 1 { return (first, cuts: true) }
            heard.bytes = hello
            let from = hello.suffix(8).reversed().reduce(0) { $0 << 8 | Int($1) }
            return (welcome + Wire.frame(2, Wire.deflated(Data(all.dropFirst(from))), rsv1: true), cuts: false)
        }))
        let stream = TerminalStream(control: control, sessionID: "session:1", blockID: "block:1"), pane = Pane()
        stream.sink = pane
        stream.start()
        await until { pane.output.count >= output.count }
        XCTAssertEqual(heard.bytes, Data(DataFrame.resumeHello(token: token, received: UInt64(ends[2]))))
        XCTAssertTrue(pane.output == output, "\(pane.output.count) bytes of \(output.count)")
        XCTAssertEqual(rex.count("data.connect"), 1, "one start")
        stream.stop()
        control.invalidate()
    }

    @MainActor
    private final class Pane: TerminalSink {
        var output = Data()
        func streamReset(cols: Int, rows: Int) {}
        func streamSnapshot(_ text: String) {}
        func streamGhosttySnapshot(_ part: GhosttySnapshotPart) -> Bool { true }
        func streamFeed(_ bytes: UnsafeBufferPointer<UInt8>) { output.append(bytes) }
        func streamResized(cols: Int, rows: Int, owner: String?) {}
        func streamTheme(_ theme: JSONObject) {}
        func streamExited(code: Int?) {}
        func streamStatus(_ status: TerminalStream.Status) {}
    }

    /// What can't be made smaller gets a little larger, so a message at the limit is over it as it
    /// comes. The limit is for the message.
    func testAMessageAtTheLimitMayBeLargerCompressed() async throws {
        for limit in [1500, 1 << 20] {
            let noise = Data((0..<limit + 1).map { _ in UInt8.random(in: 0...255) })
            let packed = Wire.deflated(noise.dropLast()), half = packed.count / 2
            XCTAssertGreaterThan(packed.count, limit)
            rig.server.answer(with: after(Wire.frame(2, packed, rsv1: true) + Wire.frame(2, packed.prefix(half), fin: false, rsv1: true) + Wire.frame(0, packed.dropFirst(half)), extra: Self.agreed))
            let s = rig.socket(limit: limit)
            for _ in 0..<2 {
                let got = try await within(5) { try await s.receive() }
                XCTAssertTrue(got == noise.dropLast(), "\(limit)")
            }
            s.abort()
            // One byte more is too much, compressed, plain, and plain in fragments.
            for (extra, frames) in [(Self.agreed, Wire.frame(2, Wire.deflated(noise), rsv1: true)), (Self.agreed, Wire.frame(2, noise)), ("", Wire.frame(2, noise)),
                                    ("", Wire.frame(2, noise.prefix(half), fin: false) + Wire.frame(0, noise.dropFirst(half)))] {
                let error = await ends(after(frames, extra: extra), limit: limit) as NSError?
                XCTAssertEqual(error?.domain, NSPOSIXErrorDomain, "\(limit)")
                XCTAssertEqual(error?.code, Int(EMSGSIZE), "\(limit)")
            }
        }
    }

    private enum Ending { case close(UInt16), closeAndMore, frame([UInt8]), eof, keyChanged, closeThenKeyChanged, none, answersClose }
    private enum Why: String { case closed, lost, cancelled, broken, keyChanged, other }

    private static func why(_ error: (any Error)?) -> Why {
        switch error {
        case let e as SSHFailure where e.reason == .protocolBroken: .broken
        case let e as SSHFailure where e.reason == .hostKeyChanged: .keyChanged
        case let e as URLError where e.code == .cancelled: .cancelled
        case let e as URLError where e.code == .networkConnectionLost: .lost
        case let e as NSError where e.domain == NSPOSIXErrorDomain && e.code == Int(ENOTCONN): .closed
        default: .other
        }
    }

    /// Every way a socket ends, with messages that nobody took yet and without: what a reader is
    /// told that reads on, and one that calls `abort` or `close` first, and the close code. A file
    /// that lacks a part must never look whole (1000), nor a request unanswered (4006) that was. That
    /// the block is closed (4000) and that nothing can be resumed (1013) is told in any case.
    func testHowASocketEndsAndWithWhichCloseCode() async throws {
        let one = Wire.frame(2, Wire.deflated(Data([1])), rsv1: true)
        let broken = one + Wire.frame(2, Data([0xFF]), rsv1: true) + one
        let cut = one + Wire.frame(2, Wire.deflated(Data([1])), fin: false, rsv1: true)
        let hollow = one + Wire.frame(2, Data(), fin: false), hollowLater = cut + Wire.frame(0, Data(), fin: false)
        typealias End = (why: Why, code: Int)
        // What came, how it ended, how many messages are read, the end then, and the end for who leaves with them unread.
        typealias Row = (String, Data, Ending, Int, read: End?, left: End)
        let told = [4000, 1013].flatMap { code -> [Row] in
            [("nothing", Data(), .close(UInt16(code)), 0, (.closed, code), (.closed, code)),
             ("a message", one, .close(UInt16(code)), 1, (.closed, code), (.cancelled, code)),
             ("a broken one", broken, .close(UInt16(code)), 1, (.broken, code), (.cancelled, code)),
             ("a cut one", cut, .close(UInt16(code)), 1, (.broken, code), (.broken, code))]
        }
        let rows: [Row] = told + [
            ("nothing", Data(), .close(1000), 0, (.closed, 1000), (.closed, 1000)),
            ("a message", one, .close(1000), 1, (.closed, 1000), (.cancelled, 0)),
            ("a broken one", broken, .close(1000), 1, (.broken, 0), (.cancelled, 0)),
            ("a cut one", cut, .close(1000), 1, (.broken, 0), (.broken, 0)),
            ("an empty first fragment", hollow, .close(1000), 1, (.broken, 0), (.broken, 0)),
            ("an empty later fragment", hollowLater, .close(1000), 1, (.broken, 0), (.broken, 0)),
            ("a message", one, .closeAndMore, 1, (.closed, 1000), (.cancelled, 0)),
            // A frame against the rules: masked, and a ping in fragments, which the library finds.
            ("a message", one, .frame([0x82, 0x81, 0, 0, 0, 0, 1]), 1, (.broken, 0), (.broken, 0)),
            ("a message", one, .frame([0x09, 1, 1]), 1, (.broken, 0), (.broken, 0)),
            ("nothing", Data(), .close(4006), 0, (.closed, 4006), (.closed, 4006)),
            ("a message", one, .close(4006), 1, (.closed, 4006), (.cancelled, 0)),
            ("a broken one", broken, .close(4006), 1, (.broken, 0), (.cancelled, 0)),
            ("a cut one", cut, .close(4006), 1, (.broken, 0), (.broken, 0)),
            ("nothing", Data(), .eof, 0, (.lost, 0), (.lost, 0)),
            ("a message", one, .eof, 1, (.lost, 0), (.cancelled, 0)),
            ("a broken one", broken, .eof, 1, (.broken, 0), (.cancelled, 0)),
            ("a cut one", cut, .eof, 1, (.lost, 0), (.cancelled, 0)),
            ("nothing", Data(), .keyChanged, 0, (.keyChanged, 0), (.keyChanged, 0)),
            ("a message", one, .keyChanged, 1, (.keyChanged, 0), (.keyChanged, 0)),
            ("a broken one", broken, .keyChanged, 1, (.keyChanged, 0), (.keyChanged, 0)),
            ("a cut one", cut, .keyChanged, 1, (.keyChanged, 0), (.keyChanged, 0)),
            ("a message", one, .closeThenKeyChanged, 1, (.keyChanged, 1000), (.keyChanged, 0)),
            ("a broken one", broken, .closeThenKeyChanged, 1, (.keyChanged, 0), (.keyChanged, 0)),
            // Nothing but our own end.
            ("nothing", Data(), .none, 0, nil, (.cancelled, 0)),
            ("a message", one, .none, 0, nil, (.cancelled, 0)),
            ("a broken one", broken, .none, 0, nil, (.cancelled, 0)),
        ]
        for (came, wire, ending, count, read, left) in rows {
            for leave in [nil, { $0.abort() }, { $0.close() }] as [((SSHDataSocket) -> Void)?] {
                guard let expected = leave == nil ? read : left else { continue }
                let what = "\(came), \(ending), \(leave == nil ? "read" : "left")"
                let (socket, s, rig, link) = try await arrived(wire, ending)
                defer { link.close(); rig.server.stop() }
                leave?(s)
                if leave == nil {
                    for _ in 0..<count {
                        let got = try await within(5) { try await s.receive() }
                        XCTAssertEqual(got, Data([1]), what)
                    }
                }
                await until { socket.state == .completed }
                for _ in 0..<2 {
                    let error = await failure(within: 5) { _ = try await s.receive() }
                    XCTAssertEqual(Self.why(error), expected.why, "\(what): \(String(describing: error))")
                    XCTAssertEqual(s.closeCode, expected.code, what)
                    XCTAssertEqual(socket.closeReason == nil, expected.code == 0, what)
                }
            }
        }
    }

    /// The computer closes a tunnel's block while the browser is slow to take the answer and still
    /// sends. The send fails first, and ends the socket with a part of the answer unread. The relay
    /// still says that the block is closed, or the next connections would go to it too.
    func testATunnelWhoseSendFailsStillSaysThatItsBlockIsClosed() async throws {
        let (_, s, rig, link) = try await arrived(Wire.frame(2, Data([1])) + Wire.frame(2, Data([2])), .close(4000))
        defer { link.close(); rig.server.stop() }
        let told = Told(), browser = SlowBrowser(told)
        let end = try await within(10) { await TunnelRelay(socket: Aborted(s, told), local: browser).run() }
        XCTAssertEqual(end, .blockClosed)
        XCTAssertEqual(told.all, ["write", "abort", "reset"])
    }

    /// Sends something once the first bytes are here, and takes them once the socket was aborted.
    private final class SlowBrowser: TunnelLocal {
        private let told: Told
        init(_ told: Told) { self.told = told }
        private func wait(for what: String) async throws {
            while !told.all.contains(what) { try await Task.sleep(for: .milliseconds(5)) }
        }
        func read(max: Int) async throws -> Data? { try await wait(for: "write"); return Data("more".utf8) }
        func write(_ data: Data) async throws { told.add("write"); try await wait(for: "abort") }
        func finishWriting() {}
        func close() {}
        func reset() { told.add("reset") }
        func rewind() -> Bool { false }
    }

    /// `socket`, and says when it is aborted.
    private final class Aborted: TunnelSocket {
        private let socket: SSHDataSocket, told: Told
        init(_ socket: SSHDataSocket, _ told: Told) { (self.socket, self.told) = (socket, told) }
        func send(_ data: Data) async throws { try await socket.send(data) }
        func receive() async throws -> Data? { try await socket.receive() }
        func ping() async throws { try await socket.ping() }
        func close() { socket.close() }
        func abort() { socket.abort(); told.add("abort") }
        var closeCode: Int { socket.closeCode }
    }

    /// Our own close, which the computer answers with the same code. What it threw away, and what
    /// still came before the answer, was not read.
    func testACloseThatThrewMessagesAwayHasNoCode() async throws {
        let one = Wire.frame(2, Wire.deflated(Data([1])), rsv1: true)
        for (came, late, why, code) in [(Data(), Data(), Why.closed, 1000), (one, Data(), .cancelled, 0), (Data(), one, .cancelled, 0)] {
            let (socket, s, rig, link) = try await arrived(came, .answersClose, late: late)
            s.close()
            if !came.isEmpty {
                let error = await failure(within: 5) { _ = try await s.receive() }
                XCTAssertEqual(Self.why(error), .cancelled)
            }
            await until { socket.state == .completed }
            let error = await failure(within: 5) { _ = try await s.receive() }
            XCTAssertEqual(Self.why(error), why, "\(came.count), \(late.count)")
            XCTAssertEqual(s.closeCode, code, "\(came.count), \(late.count)")
            link.close()
            rig.server.stop()
        }
    }

    /// A socket nobody has read from, once `wire` is in its inbox and it ended as `ending` says.
    private func arrived(_ wire: Data, _ ending: Ending, late: Data = Data()) async throws -> (SSHWebSocket, SSHDataSocket, Rig, SSHLink) {
        @Sendable func close(_ code: UInt16) -> Data { Wire.frame(8, Data([UInt8(code >> 8), UInt8(code & 0xFF)]) + Data("bye".utf8)) }
        var end = Data(), then = TestSSHServer.Then.nothing
        switch ending {
        case .close(let code): end = close(code)
        case .closeThenKeyChanged: end = close(1000)
        // Nothing counts that comes behind a close: a masked frame, and one too long.
        case .closeAndMore: end = close(1000) + Data([0x82, 0x81, 0, 0, 0, 0, 1, 0x82, 127, 0, 0, 0, 1, 0, 0, 0, 0])
        case .frame(let bytes): end = Data(bytes)
        case .eof: then = .endsItsSide
        case .answersClose:
            then = .hears { got in Wire.sent(got).contains { $0.first == 0x88 } ? (late + close(1000), cuts: false) : nil }
        case .keyChanged, .none: break
        }
        let rig = try await Rig()
        rig.server.answer(with: after(wire + Wire.pong(1) + end, extra: Self.agreed, then: then))
        let link = rig.link(), told = Told()
        let socket = SSHWebSocket(link: link, path: "api/data", subprotocol: "rex.data.bytes.v1", ownsLink: false)
        socket.sendPing { _ in told.add("pong") }
        socket.resume()
        await until { !told.all.isEmpty }
        switch ending {
        case .close, .closeAndMore, .frame, .eof, .closeThenKeyChanged: await until { socket.state == .completed }
        case .keyChanged, .none, .answersClose: break
        }
        switch ending {
        case .keyChanged, .closeThenKeyChanged:
            rig.memory.trust(HostKey(blob: Data("another".utf8)), port: rig.port)
            rig.server.rekey()
            await until { (try? await link.loop.submit { link.failure != nil }.get()) == true && socket.state == .completed }
        default: break
        }
        return (socket, SSHDataSocket(socket), rig, link)
    }

    /// A message nobody took yet turns out to be broken when the computer has closed the socket
    /// already, as after a file's last byte. The close must not make it look whole.
    func testABrokenMessageOutranksTheCloseThatCameAfterIt() async throws {
        let chunk = Data("a file's bytes".utf8), packed = Wire.deflated(chunk)
        let closed = Data([0x88, 5, 0x03, 0xE8]) + Data("bye".utf8)
        for (what, broken) in [("cut", Wire.frame(2, packed.dropLast(3), rsv1: true)), ("no UTF-8", Data([0x81, 2, 0xFF, 0xFE]))] {
            rig.server.answer(with: after(Wire.frame(2, packed, rsv1: true) + broken + Wire.frame(2, packed, rsv1: true) + closed, extra: Self.agreed))
            let socket = SSHWebSocket(link: rig.link(), path: "api/data", subprotocol: "rex.data.bytes.v1", ownsLink: true)
            socket.resume()
            let s = SSHDataSocket(socket)
            await until { s.closeCode == 1000 }
            let first = try await within(5) { try await s.receive() }
            XCTAssertEqual(first, chunk, what)
            for _ in 0..<2 {
                let error = await failure(within: 5) { _ = try await s.receive() }
                guard case .protocolBroken = error as? SSHFailure else { return XCTFail("\(what): \(String(describing: error))") }
                XCTAssertEqual(s.closeCode, 0, what)
                XCTAssertNil(socket.closeReason, what)
            }
        }
    }

    /// The limit is for what a message becomes, and nothing is made of the rest of a larger one.
    func testACompressedMessageOverTheLimitEndsTheSocket() async {
        for size in [1501, 64 << 20] {
            let error = await ends(after(Wire.frame(2, Wire.deflated(Data(count: size)), rsv1: true), extra: Self.agreed), limit: 1 << 16 > size ? 1500 : 1 << 20) as NSError?
            XCTAssertEqual(error?.domain, NSPOSIXErrorDomain, "\(size)")
            XCTAssertEqual(error?.code, Int(EMSGSIZE), "\(size)")
        }
    }

    /// The end in the middle of a message: the whole ones before it are read, and nothing of it.
    func testACompressedMessageThatIsCutIsNotRead() async throws {
        let one = Data("one".utf8), two = Wire.frame(2, Wire.deflated(Data(repeating: 7, count: 9000)), rsv1: true)
        for cut in [two.dropLast(3), Wire.frame(2, Wire.deflated(one), fin: false, rsv1: true)] {
            rig.server.answer(with: after(Wire.frame(2, Wire.deflated(one), rsv1: true) + cut, extra: Self.agreed, then: .endsItsSide))
            let s = rig.socket()
            let got = try await within(5) { try await s.receive() }
            XCTAssertEqual(got, one)
            let error = await failure(within: 5) { _ = try await s.receive() }
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }
    }

    /// Messages that grow a thousandfold, and many more behind them, come while nobody reads: they
    /// wait as they came, a pong among them keeps its place, and the computer is held back until
    /// they are read.
    func testCompressedMessagesNobodyReadsStaySmall() async throws {
        let count = 600, mark = 100, size = 1 << 20
        let messages = (0..<count).map { i in Wire.frame(2, Wire.deflated(Data(repeating: UInt8(truncatingIfNeeded: i), count: size)), rsv1: true) }
        let more = Wire.frame(2, Data(count: 65_536)), moreCount = 64
        let wire = messages[..<mark].reduce(Data(), +) + Wire.pong(1) + messages[mark...].reduce(Data(), +) + (0..<moreCount).reduce(Data()) { all, _ in all + more }
        rig.server.answer(with: after(wire, extra: Self.agreed))
        let link = rig.link()
        let socket = SSHWebSocket(link: link, path: "api/data", subprotocol: "rex.data.terminal.v1", ownsLink: true)
        let s = SSHDataSocket(socket), told = Told()
        socket.sendPing(behindMessages: true) { _ in told.add("pong") }
        let before = Self.footprint
        socket.resume()
        await until { (try? await link.loop.submit { socket.heldPongs.count }.get()) == 1 }
        let holds: @Sendable () async -> Bool = { (try? await link.loop.submit { socket.holdsReads }.get()) == true }
        await until { await holds() }
        var last = -1
        await until {
            defer { last = self.rig.server.sentToClient }
            try? await Task.sleep(for: .milliseconds(500))
            return self.rig.server.sentToClient == last
        }
        // What waits here and in the channel's window, and the read that passed the threshold.
        XCTAssertGreaterThan(last, SSHWebSocket.readAhead)
        XCTAssertLessThan(last, 4 * SSHWebSocket.readAhead)
        XCTAssertGreaterThan(wire.count, 4 << 20)
        let stillHolds = await holds()
        XCTAssertTrue(stillHolds)
        XCTAssertLessThan(Self.footprint - before, 64 << 20)
        for i in 0..<count {
            let got = try await within(5) { try await s.receive() }
            guard got?.count == size, got?.first == UInt8(truncatingIfNeeded: i), got?.last == got?.first else { return XCTFail("message \(i)") }
            XCTAssertEqual(told.all.count, i < mark ? 0 : 1, "at message \(i)")
        }
        for _ in 0..<moreCount {
            let got = try await within(5) { try await s.receive() }
            XCTAssertEqual(got?.count, 65_536)
        }
        XCTAssertGreaterThan(rig.server.sentToClient, wire.count)
        s.abort()
    }

    /// This process's memory, in bytes.
    private static var footprint: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return Int(info.phys_footprint)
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
            let error = await failure(within: 20) { try await upload.value }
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
            ("empty fragments without end", [0x02, 0] + [UInt8](repeating: 0, count: 2 * 65_536)),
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
        // One byte over it, and nothing says that the message is over.
        let first = Wire.frame(2, Data(count: 1501), fin: false)
        let later = Wire.frame(2, Data(count: 1000), fin: false) + Wire.frame(9, Data([1])) + Wire.frame(0, Data(count: 501), fin: false)
        for (what, frames) in [("whole", whole), ("pieces", pieces), ("first", first), ("later", later)] {
            for extra in ["", Self.agreed] {
                let error = await ends(after(frames, extra: extra), limit: 1500) as NSError?
                XCTAssertEqual(error?.domain, NSPOSIXErrorDomain, "\(what), \(extra)")
                XCTAssertEqual(error?.code, Int(EMSGSIZE), "\(what), \(extra)")
            }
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
                       after(Data(), extra: "Sec-WebSocket-Protocol: rex.control.v1\r\n")] {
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
