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
        policy.waits = [0.2]
        control = RexControl(address: "http://127.0.0.1:\(try await relay.start())",
                             client: ClientInfo(name: "test", version: "0", label: "test"), governor: ReconnectGovernor(policy: policy))
    }

    override func tearDown() async throws {
        control?.invalidate()
        relay?.stop()
        server?.stop()
    }

    /// Half a megabyte takes 2 s, and the pong is behind it, a second after its deadline.
    func testAReplyThatIsStillArrivingIsNoSilence() async throws {
        server.reply("block_creator.list", ["fill": String(repeating: "x", count: 512 * 1024)])
        try await control.connect()
        let control = control!
        var drops: [Duration] = []
        let start = ContinuousClock.now
        control.onStateChange = { if case .failed = $0 { drops.append(ContinuousClock.now - start) } }
        var answered: Duration?
        let call = Task {
            _ = try? await control.call("block_creator.list")
            answered = ContinuousClock.now - start
        }
        await pump()
        control.checkLiveness()
        await call.value

        XCTAssertEqual(drops, [], "dropped while the reply arrived")
        XCTAssertGreaterThan(answered ?? .zero, .milliseconds(1500), "the whole reply came, later than the pong's deadline")

        // The connection that is up now goes silent.
        let up = await eventually { control.state == .connected }
        XCTAssertTrue(up)
        drops = []
        relay.hold()
        control.checkLiveness()
        let ended = await eventually { !drops.isEmpty }
        XCTAssertTrue(ended, "a computer that says nothing is given up")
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
            to.send(content: data, completion: .idempotent)
            let wait = slowly ? Double(data.count) / Double(self.rate) : 0
            self.queue.asyncAfter(deadline: .now() + wait) { self.pass(from: from, to: to, slowly: slowly) }
        }
    }
}
