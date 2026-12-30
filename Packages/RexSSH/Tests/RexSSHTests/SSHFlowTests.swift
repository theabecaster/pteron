import XCTest
@testable import RexKit
@testable import RexSSH

/// Traffic that shares one connection: a pane's flood beside a pane that is typed into, and new
/// keys while bytes move.
final class SSHFlowTests: XCTestCase {
    /// On a link of 1 MB/s, 10 MB take 10 s. A key typed meanwhile in another pane is answered
    /// after what was already under way, which the window holds to a quarter of a second, and not
    /// after the flood.
    func testAKeysAnswerPassesAFloodOnASlowLink() async throws {
        let rig = try await Rig(), data = try FakeDataServer(), slow = SlowLink()
        defer { rig.server.stop(); data.stop(); slow.stop() }
        rig.server.answer(with: .port(await data.start()))
        let port = try await slow.start(to: rig.port, bytesPerSecond: 1 << 20)
        rig.memory.trust(rig.server.shownKey, port: port)
        let link = rig.link(port: port)
        let pane = rig.socket(on: link), typed = rig.socket(on: link)
        try await within(20) { try await pane.ping(); try await typed.ping() }

        let total = 10 << 20
        let flood = Task {
            var got = 0
            try await pane.send(FakeDataServer.flood(total))
            while got < total { got += try await pane.receive()?.count ?? 0 }
        }
        try await Task.sleep(for: .seconds(1))
        var times: [Duration] = []
        for i in 0..<10 {
            let key = Data([UInt8(i)])
            let start = ContinuousClock.now
            let back = try await within(15) { try await typed.send(key); return try await typed.receive() }
            XCTAssertEqual(back, key)
            times.append(ContinuousClock.now - start)
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertLessThan(data.sent, total + 1)
        let middle = times.sorted()[5]
        print("key's answer beside a flood on 1 MB/s: median \(middle), slowest \(times.max()!)")
        XCTAssertLessThan(middle, .milliseconds(1000))
        try await within(60) { try await flood.value }
        link.close()
    }

    /// The host key is checked at every key exchange. When it isn't the trusted one any more in the
    /// middle of a connection, every socket of it says so, and not that the connection was lost.
    func testAChangedKeyInTheMiddleIsSaidByEverySocket() async throws {
        let rig = try await Rig(rekeyEvery: 1 << 20), data = try FakeDataServer()
        defer { rig.server.stop(); data.stop() }
        rig.server.answer(with: .port(await data.start()))
        let link = rig.link()
        let pane = rig.socket(on: link), other = rig.socket(on: link)
        try await within(10) { try await pane.ping(); try await other.ping() }
        rig.memory.trust(HostKey(blob: Data("another".utf8)), port: rig.port)
        try await pane.send(FakeDataServer.flood(8 << 20))
        for s in [pane, other] {
            let error = await failure { while true { _ = try await s.receive() } }
            XCTAssertEqual(error as? SSHFailure, .hostKeyChanged(rig.server.shownKey))
        }
        XCTAssertEqual(try rig.memory.pin(host: "127.0.0.1", port: rig.port), .changed(rig.server.shownKey))
    }

    /// The server asks for new keys every megabyte it sends, while bytes move both ways and keys
    /// are typed. Everything arrives, whole and in order, and the trusted key passes each time.
    func testNewKeysUnderTrafficLoseNothing() async throws {
        let rig = try await Rig(rekeyEvery: 1 << 20), data = try FakeDataServer()
        defer { rig.server.stop(); data.stop() }
        rig.server.answer(with: .port(await data.start()))
        let link = rig.link()
        let down = rig.socket(on: link), up = rig.socket(on: link), typed = rig.socket(on: link)
        let total = 32 << 20, chunk = 65_536
        try await within(120) {
            try await withThrowingTaskGroup(of: Void.self) { g in
                g.addTask {
                    try await down.send(FakeDataServer.flood(total))
                    var got = 0
                    while got < total { got += try await down.receive()?.count ?? 0 }
                    XCTAssertEqual(got, total)
                }
                g.addTask {
                    for i in 0..<total / chunk { try await up.send(Data(repeating: UInt8(truncatingIfNeeded: i), count: chunk)) }
                }
                g.addTask {
                    for i in 0..<total / chunk {
                        let back = try await up.receive()
                        guard back == Data(repeating: UInt8(truncatingIfNeeded: i), count: chunk) else { return XCTFail("chunk \(i)") }
                    }
                }
                g.addTask {
                    for i in 0..<200 {
                        try await typed.send(Data([UInt8(i)]))
                        let back = try await typed.receive()
                        XCTAssertEqual(back, Data([UInt8(i)]))
                    }
                }
                try await g.waitForAll()
            }
        }
        XCTAssertGreaterThan(rig.server.rekeys, 10)
        // Not by the connections: other programs on a Mac look at ports that open.
        XCTAssertEqual(rig.server.offers.count, 1, "one connection, the whole time")
        link.close()
    }

    /// A window full of a pane's output takes 4 s here, four times what a pong and a new channel
    /// may take in silence. The connection lives on beside it and opens another pane, and ends
    /// when nothing comes any more.
    @MainActor
    func testASlowConnectionLivesBesideAFloodAndASilentOneEnds() async throws {
        let rig = try await Rig(), rex = try FakeRexServer(), data = try FakeDataServer(), slow = SlowLink()
        defer { rig.server.stop(); rex.stop(); data.stop(); slow.stop() }
        let address = try await rex.start()
        rig.server.answer(with: .port(try XCTUnwrap(URL(string: address)?.port)))
        let port = try await slow.start(to: rig.port, bytesPerSecond: 64 << 10)
        rig.memory.trust(rig.server.shownKey, port: port)
        var policy = ReconnectPolicy()
        policy.pongDeadline = 1
        policy.pongDeadlineExpensive = 1
        let transport = rig.transport(port: port)
        transport.limit.step = .seconds(1)
        let control = RexControl(address: "ssh://someone@127.0.0.1", client: ClientInfo(name: "test", version: "0", label: "test"),
                                 transport: transport, governor: ReconnectGovernor(policy: policy))
        try await control.connect()
        rig.server.answer(with: .port(await data.start()))

        let pane = try control.openDataSocket(subprotocol: "rex.data.terminal.v1")
        try await pane.send(FakeDataServer.flood(64 << 20))
        let reading = Task { while try await pane.receive() != nil {} }
        try await Task.sleep(for: .seconds(1))
        let start = ContinuousClock.now
        control.checkLiveness()
        let other = try XCTUnwrap(control.openDataSocket(subprotocol: "rex.data.terminal.v1") as? SSHDataSocket)
        try await within(30) { try await control.ping() }
        let pong = ContinuousClock.now - start
        try await within(30) { try await other.ping() }
        // The channel was asked for after the ping, so its answer is behind the pong.
        XCTAssertGreaterThan(pong, .seconds(1), "or this proves nothing")
        XCTAssertEqual(control.state, .connected)
        XCTAssertEqual(rig.server.accepted, 1)

        slow.hold()
        control.checkLiveness()
        await until(10) { control.state != .connected }
        control.invalidate()
        _ = await reading.result
    }
}
