import XCTest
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
        rig.pins.trust(rig.server.shownKey, port: port)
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
}
