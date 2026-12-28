import XCTest
@testable import RexKit
@testable import RexSSH

/// A `RexControl` over SSH: its calls, its drops and what shares its connection.
@MainActor
final class SSHTransportTests: XCTestCase {
    private let client = ClientInfo(name: "test", version: "0", label: "test")

    private func rig(_ credential: SSHCredential? = nil) async throws -> (Rig, FakeRexServer, RexControl) {
        let rig = try await Rig(), rex = try FakeRexServer()
        let address = await rex.start()
        let port = try XCTUnwrap(URL(string: address)?.port)
        rig.server.answer(with: .port(port))
        return (rig, rex, RexControl(address: "ssh://someone@127.0.0.1", client: client, transport: rig.transport(credential)))
    }

    func testTheControlConnectionRunsOverSSH() async throws {
        let (rig, rex, control) = try await rig()
        defer { rig.server.stop(); rex.stop() }
        rex.reply("session.list", ["sessions": [String](), "note": "one"])
        try await control.connect()
        XCTAssertEqual(control.state, .connected)
        let answer = try await control.call("session.list")
        XCTAssertEqual(answer.str("note"), "one")
        // A large request, and the socket's own ping.
        _ = try? await control.call("session.list", ["pad": String(repeating: "x", count: 500_000)])
        XCTAssertGreaterThan(rex.largestMessage, 500_000)
        try await control.ping()
        XCTAssertEqual(rig.server.accepted, 1)
        control.invalidate()
        await until { rex.connectionCount == 0 || rig.server.opened.count == 1 }
    }

    /// The connection is made again over a new link with one new sign-in, and the client is the
    /// one it was.
    func testALostLinkIsMadeAgain() async throws {
        let (rig, rex, control) = try await rig()
        defer { rig.server.stop(); rex.stop() }
        try await control.connect()
        rig.server.dropAll()
        await until { control.state != .connected }
        await until(20) { control.state == .connected }
        XCTAssertEqual(rig.server.offers.count, 2)
        XCTAssertEqual(rex.lastHello?.str("reconnect_token"), "t1")
        control.invalidate()
    }

    /// Rex's own close, with its code and its words, as `RexControl` sorts it.
    func testRexsRefusalKeepsItsCodeAndReason() async throws {
        let (rig, rex, control) = try await rig()
        defer { rig.server.stop(); rex.stop() }
        rex.refuse(code: 1008, reason: "no common API revision; update the server")
        do {
            try await control.connect()
            XCTFail("refused")
        } catch let f as ConnectionFailure {
            XCTAssertEqual(f.closeCode, 1008)
            XCTAssertEqual(f.revisionRefusal, .updateServer)
        }
        control.invalidate()
    }

    /// SSH's own failures reach the connection's owner by number.
    func testARefusedSignInIsSaidByItsNumber() async throws {
        let (rig, rex, control) = try await rig(.password("wrong"))
        defer { rig.server.stop(); rex.stop() }
        do {
            try await control.connect()
            XCTFail("refused")
        } catch let f as ConnectionFailure {
            XCTAssertEqual(f.domain, SSHFailure.errorDomain)
            XCTAssertEqual(f.code, SSHFailure.signInRefused.errorCode)
        }
        XCTAssertEqual(rex.helloCount, 0)
        control.invalidate()
    }

    /// Terminal streams, files and a browser's tunnels are channels of the one connection, and go
    /// with it.
    func testEverySocketSharesTheOneConnectionAndEndsWithIt() async throws {
        let (rig, rex, control) = try await rig()
        let data = try FakeDataServer()
        defer { rig.server.stop(); rex.stop(); data.stop() }
        try await control.connect()
        // From here the path leads to the data server; the control socket keeps its channel.
        let rexSocket = rig.server.socket(), dataSocket = TestSSHServer.Socket.port(await data.start())
        rig.server.answer(with: dataSocket)

        let pane = try XCTUnwrap(control.openDataSocket(subprotocol: "rex.data.terminal.v1") as? SSHDataSocket)
        let welcome = try await pane.handshake(Data([0x01] + [UInt8](repeating: 1, count: 16)), within: 5, sleep: { try? await Task.sleep(for: $0) })
        XCTAssertEqual(try DataFrame.welcome([UInt8](XCTUnwrap(welcome))).token, FakeDataServer.token)

        let session = try XCTUnwrap(control.makeTunnelSession())
        let tunnel = try await session.open(ticket: Data(repeating: 3, count: 16).base64EncodedString())
        try await tunnel.send(Data("GET /".utf8))
        let back = try await tunnel.receive()
        XCTAssertEqual(back, Data("GET /".utf8))
        XCTAssertEqual(rig.server.accepted, 1)
        XCTAssertEqual(rig.server.opened.count, 3)

        rig.server.dropAll()
        await until { data.ends == [.vanished, .vanished] }
        let paneEnd = await failure { _ = try await pane.receive() }
        let tunnelEnd = await failure { _ = try await tunnel.receive() }
        XCTAssertEqual((paneEnd as? URLError)?.code, .networkConnectionLost)
        XCTAssertEqual((tunnelEnd as? URLError)?.code, .networkConnectionLost)

        // Connected again, the pane's stream goes on where it was.
        rig.server.answer(with: rexSocket!)
        await until(20) { control.state == .connected }
        rig.server.answer(with: dataSocket)
        let again = try control.openDataSocket(subprotocol: "rex.data.terminal.v1")
        let resumed = try await again.handshake(Data(DataFrame.resumeHello(token: FakeDataServer.token, received: 32)), within: 5,
                                                sleep: { try? await Task.sleep(for: $0) })
        XCTAssertNoThrow(try DataFrame.welcome([UInt8](XCTUnwrap(resumed))))
        XCTAssertEqual(data.resumes, [32])
        session.invalidate()
        control.invalidate()
    }

    /// A channel nobody here asked for is refused, and the connection goes on.
    func testTheComputerCannotOpenAChannel() async throws {
        let (rig, rex, control) = try await rig()
        defer { rig.server.stop(); rex.stop() }
        try await control.connect()
        let server = rig.server
        for _ in 0..<3 {
            let error = await failure(within: 5) { try await server.openChannelToClient() }
            XCTAssertNotNil(error)
        }
        try await control.ping()
        XCTAssertEqual(control.state, .connected)
        control.invalidate()
    }

    /// The server sees a client that left, not one that vanished, and the connection goes down.
    func testInvalidateClosesWithACloseFrameAndTakesTheConnectionDown() async throws {
        let rig = try await Rig(), data = try FakeDataServer()
        defer { rig.server.stop(); data.stop() }
        rig.server.answer(with: .port(await data.start()))
        let transport = rig.transport()
        let control = transport.controlSocket()
        control.resume()
        try await within(10) { try await control.awaitPong() }
        let pane = transport.dataSocket("rex.data.terminal.v1")
        try await pane.ping()
        control.cancel(with: .normalClosure, reason: nil)
        transport.finish(closing: control)
        await until(3) { control.state == .completed }
        await until { data.ends.count == 2 }
        XCTAssertTrue(data.ends.contains(.closed(1000)))
        XCTAssertTrue(data.ends.contains(.vanished), "the pane's stream, which Rex keeps")
    }

    /// An attempt that is replaced leaves no connection behind, and neither does one that was
    /// never let go on.
    func testANewAttemptDropsTheOldLink() async throws {
        let silent = try await Silent(), rig = try await Rig()
        defer { silent.stop(); rig.server.stop() }
        let transport = rig.transport(port: silent.port)
        let first = transport.controlSocket()
        first.resume()
        await until { silent.accepted == 1 }
        let second = transport.controlSocket()
        await until(2) { first.state == .completed }
        transport.finish(closing: nil)
        second.resume()
        await until(2) { second.state == .completed }
        XCTAssertEqual(silent.accepted, 1)
    }

    func testWithNoConnectionThereIsNothingToOpen() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        let socket = rig.transport().dataSocket(BytesStream.subprotocol)
        do {
            try await socket.send(Data([1]))
            XCTFail("sent")
        } catch {
            XCTAssertEqual((error as? RexError)?.neverSent, true)
        }
        XCTAssertEqual(rig.server.accepted, 0)
    }
}
