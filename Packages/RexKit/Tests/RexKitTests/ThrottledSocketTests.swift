import Network
import XCTest
@testable import RexKit

/// The real `RexControl` over a real URLSession, through a relay on this computer that lets
/// 256 KiB a second through: what the model of a weak link (`WeakLink`) can't show, because
/// URLSession says nothing of a message that is still arriving.
@MainActor
final class ThrottledSocketTests: XCTestCase {
    private var server: FakeRexServer!
    private var relay: SlowRelay!
    private var control: RexControl!

    override func setUp() async throws {
        server = try FakeRexServer()
        let address = try await server.start()
        relay = try SlowRelay(to: XCTUnwrap(URL(string: address)?.port), bytesPerSecond: 256 * 1024)
        var policy = ReconnectPolicy()
        policy.pongDeadline = 1
        policy.pongDeadlineLongCall = 15
        policy.waits = [0.2]
        control = RexControl(address: "http://127.0.0.1:\(try await relay.start())",
                             client: ClientInfo(name: "test", version: "0", label: "test"), governor: ReconnectGovernor(policy: policy))
    }

    override func tearDown() async throws {
        control?.invalidate()
        relay?.stop()
        server?.stop()
    }

    /// Half a megabyte takes 2 s. The ping leaves while it arrives, and its pong is behind it.
    func testAReplyThatIsStillArrivingIsNoSilence() async throws {
        server.reply("block_creator.list", ["fill": String(repeating: "x", count: 512 * 1024)])
        try await control.connect()
        let control = control!
        var drops = 0
        control.onStateChange = { if case .failed = $0 { drops += 1 } }
        let before = relay.passed
        let call = Task { (try? await control.call("block_creator.list")) != nil }
        let arriving = await eventually { relay.passed > before + 16 * 1024 }
        XCTAssertTrue(arriving)

        // Throws when the connection is dropped first.
        let pinged = ContinuousClock.now
        try await control.ping()
        XCTAssertGreaterThan(ContinuousClock.now - pinged, .seconds(1), "a pong inside the plain deadline proves nothing")
        let answered = await call.value
        XCTAssertTrue(answered)
        XCTAssertEqual(drops, 0)

        // The computer goes silent. No ping is out, so this one finds it.
        relay.hold()
        let asked = ContinuousClock.now
        do {
            try await control.ping()
            XCTFail("a pong came through a relay that passes nothing")
        } catch {}
        XCTAssertEqual(drops, 1)
        XCTAssertGreaterThan(ContinuousClock.now - asked, .milliseconds(900), "given up at the deadline, not by an error")
    }
}

/// A TCP relay on the loopback address that passes the server's bytes on at a rate.
private final class SlowRelay: @unchecked Sendable {
    // `@unchecked`: every stored property is read and written on `queue`.
    private let queue = DispatchQueue(label: "test.slow-relay")
    private let listener: NWListener
    private let port: NWEndpoint.Port
    private let rate: Int
    private var held = false
    private var fromServer = 0
    /// When the bytes passed so far are through at the rate.
    private var due = DispatchTime.now()
    private var connections: [NWConnection] = []

    init(to port: Int, bytesPerSecond: Int) throws {
        self.port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(port)))
        rate = bytesPerSecond
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] client in
            guard let self else { return }
            let server = NWConnection(host: .ipv4(.loopback), port: self.port, using: .tcp)
            self.connections += [client, server]
            client.start(queue: self.queue)
            server.start(queue: self.queue)
            self.pass(from: client, to: server, slowly: false)
            self.pass(from: server, to: client, slowly: true)
        }
    }

    func start() async throws -> UInt16 { try await listener.listen(on: queue) }

    /// The server's bytes that went through so far.
    var passed: Int { queue.sync { fromServer } }

    /// From now on nothing passes, either way, and both ends stay open.
    func hold() { queue.sync { held = true } }

    func stop() {
        queue.sync {
            listener.cancel()
            for c in connections { c.cancel() }
            connections = []
        }
    }

    private func pass(from: NWConnection, to: NWConnection, slowly: Bool) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self, !self.held else { return }
            guard let data, !data.isEmpty, error == nil else {
                if isComplete || error != nil { to.cancel() }
                return
            }
            if slowly { self.fromServer += data.count }
            to.send(content: data, completion: .idempotent)
            // By the clock and not from now: a timer that fires late on a busy computer would
            // else make every piece, and the whole reply, slower than the rate.
            var next = DispatchTime.now()
            if slowly {
                self.due = max(self.due, next - .milliseconds(200)) + Double(data.count) / Double(self.rate)
                next = max(next, self.due)
            }
            self.queue.asyncAfter(deadline: next) { self.pass(from: from, to: to, slowly: slowly) }
        }
    }
}
