import CryptoKit
import XCTest
@testable import RexKit
@testable import RexSSH

/// A `RexControl` over SSH: its calls, its drops and what shares its connection.
@MainActor
final class SSHTransportTests: XCTestCase {
    private let client = ClientInfo(name: "test", version: "0", label: "test")

    private func rig(_ key: SSHKey? = nil, cutsAtRefusal: Bool = false) async throws -> (Rig, FakeRexServer, RexControl) {
        let rig = try await Rig(cutsAtRefusal: cutsAtRefusal), rex = try FakeRexServer()
        let address = try await rex.start()
        let port = try XCTUnwrap(URL(string: address)?.port)
        rig.server.answer(with: .port(port))
        return (rig, rex, control(rig, key))
    }

    /// A connection as the app makes one at each launch, on the rig's memory. It would try again
    /// after a tenth of a second, over and over.
    private func control(_ rig: Rig, _ key: SSHKey? = nil, memory: SSHMemory? = nil) -> RexControl {
        var policy = ReconnectPolicy()
        policy.waits = [0.1]
        policy.fullJitterFirst = false
        policy.floor = 0
        policy.userSpacing = 0
        policy.budgetAttempts = 1000
        return RexControl(address: "ssh://someone@127.0.0.1", client: client, transport: rig.transport(key, memory: memory),
                          governor: ReconnectGovernor(policy: policy))
    }

    /// Everything that asks for an attempt without the person asking for another sign-in, and
    /// time for many retries.
    private func leaveAlone(_ control: RexControl) async {
        try? await Task.sleep(for: .milliseconds(600))
        control.kick(.network)
        control.kick(.foreground)
        control.kick(.user)
        try? await Task.sleep(for: .milliseconds(600))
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
        XCTAssertEqual([rig.server.accepted, rig.server.open], [1, 1])
        control.invalidate()
        await until { rig.server.open == 0 }
        XCTAssertEqual(rig.server.opened.count, 1)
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
        let (rig, rex, control) = try await rig(SSHKey(P256.Signing.PrivateKey()))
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

    private func stop(_ rig: Rig) throws -> SSHFailure? { try rig.launchedAgain().signInStop(rig.place()) }

    /// A refused key is offered once: not again by the retries, by a change of network, by moving
    /// to the computer, or by the app's next launch. Try Again offers it once more.
    func testARefusedKeyIsNotOfferedAgainUntilThePersonAsks() async throws {
        let wrong = SSHKey(P256.Signing.PrivateKey())
        let (rig, rex, control) = try await rig(wrong)
        defer { rig.server.stop(); rex.stop() }
        let first = await failure { try await control.connect() }
        XCTAssertEqual((first as? ConnectionFailure)?.sshReason, .signInRefused)
        await leaveAlone(control)
        XCTAssertEqual(rig.server.offers.count, 1)
        XCTAssertTrue(control.retryStopped)
        control.invalidate()

        let launched = self.control(rig, wrong, memory: rig.launchedAgain())
        let again = await failure { try await launched.connect() }
        XCTAssertEqual((again as? ConnectionFailure)?.sshReason, .signInRefused, "it still says why")
        await leaveAlone(launched)
        XCTAssertEqual(rig.server.offers.count, 1)

        launched.tryAgain()
        await until { rig.server.offers.count == 2 }
        await leaveAlone(launched)
        XCTAssertEqual(rig.server.offers.count, 2)
        launched.invalidate()

        // The right one, once the person asks: it signs in, and nothing is remembered.
        let right = self.control(rig, memory: rig.launchedAgain())
        _ = await failure { try await right.connect() }
        XCTAssertEqual(rig.server.offers.count, 2)
        right.tryAgain()
        await until { right.state == .connected }
        XCTAssertNil(try stop(rig))
        right.invalidate()
    }

    /// A sign-in that was cut is no refusal: the key is offered again on the normal schedule.
    func testASignInThatWasCutIsTriedAgainByItself() async throws {
        let (rig, rex, control) = try await rig()
        defer { rig.server.stop(); rex.stop() }
        rig.server.mood = .hangsUp
        let first = await failure { try await control.connect() }
        XCTAssertEqual((first as? ConnectionFailure)?.code, NSURLErrorNetworkConnectionLost)
        XCTAssertFalse(control.retryStopped)
        rig.server.mood = .judges
        await until { control.state == .connected }
        XCTAssertEqual(rig.server.offers.count, 2)
        // The success clears the count: two more cuts don't make three.
        rig.server.mood = .hangsUp
        rig.server.dropAll()
        await until { rig.server.offers.count >= 4 }
        rig.server.mood = .judges
        await until { control.state == .connected }
        control.invalidate()
    }

    /// Three cuts in a row stop it, some of them before a launch and some after; the person's tap
    /// is good for one more.
    func testThreeCutsInARowStopTheSignInAcrossLaunches() async throws {
        let (rig, rex, first) = try await rig()
        defer { rig.server.stop(); rex.stop() }
        rig.server.mood = .hangsUp
        for n in 1...2 {
            let link = SSHLink(place: rig.place(), credential: .key(SSHKey(rig.key)), memory: rig.launchedAgain())
            let error = await SSHLinkTests.outcome(link)
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
            XCTAssertEqual(rig.server.offers.count, n)
        }
        first.invalidate()
        let launched = control(rig, memory: rig.launchedAgain())
        let error = await failure { try await launched.connect() }
        XCTAssertEqual((error as? ConnectionFailure)?.sshReason, .signInCut)
        await leaveAlone(launched)
        XCTAssertEqual(rig.server.offers.count, 3)
        XCTAssertTrue(launched.retryStopped)
        launched.tryAgain()
        await until { rig.server.offers.count == 4 }
        await leaveAlone(launched)
        XCTAssertEqual(rig.server.offers.count, 4)
        rig.server.mood = .judges
        launched.tryAgain()
        await until { launched.state == .connected }
        XCTAssertNil(try stop(rig))
        launched.invalidate()
    }

    /// Nothing the phone does itself counts: it closes a sign-in that waits, as at a change of network.
    func testASignInThePhoneGaveUpIsNotCounted() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        rig.server.mood = .waits
        for n in 1...4 {
            let link = rig.link()
            async let end = SSHLinkTests.outcome(link)
            await until { rig.server.offers.count == n }
            link.close()
            _ = await end
        }
        XCTAssertNil(try stop(rig))
    }

    /// A key nobody trusts yet, and one that isn't the trusted one: the person has to look at it.
    /// Nothing is retried, and Try Again changes nothing about it.
    func testAHostKeyThatIsNotTrustedStopsTheRetries() async throws {
        let (rig, rex, _) = try await rig()
        defer { rig.server.stop(); rex.stop() }
        rig.memory.trust(HostKey(blob: Data("another".utf8)), port: rig.port)
        let changed = control(rig)
        let error = await failure { try await changed.connect() }
        XCTAssertEqual((error as? ConnectionFailure)?.sshReason, .hostKeyChanged)
        await leaveAlone(changed)
        changed.tryAgain()
        await leaveAlone(changed)
        XCTAssertTrue(changed.retryStopped)
        changed.invalidate()

        let place = rig.place(), unknown = RexControl(address: "ssh://someone@127.0.0.1", client: client,
                                                     transport: SSHTransport(place: place, key: SSHKey(P256.Signing.PrivateKey()), memory: SSHMemory(store: nil)))
        let first = await failure { try await unknown.connect() }
        XCTAssertEqual((first as? ConnectionFailure)?.sshReason, .hostKeyUnknown)
        XCTAssertTrue(unknown.retryStopped)
        XCTAssertEqual(rig.server.offers, [])
        unknown.invalidate()
    }

    /// The key changes in the middle of a connection: that ends it for good too.
    func testAKeyThatChangesInTheMiddleStopsTheConnection() async throws {
        let rig = try await Rig(rekeyEvery: 1 << 16), rex = try FakeRexServer()
        defer { rig.server.stop(); rex.stop() }
        let address = try await rex.start()
        rig.server.answer(with: .port(try XCTUnwrap(URL(string: address)?.port)))
        rex.reply("session.list", ["pad": String(repeating: "x", count: 200_000)])
        let control = control(rig)
        try await control.connect()
        rig.memory.trust(HostKey(blob: Data("another".utf8)), port: rig.port)
        _ = try? await control.call("session.list")
        await until { control.retryStopped }
        await leaveAlone(control)
        guard case .failed(let f) = control.state else { return XCTFail("\(control.state)") }
        XCTAssertEqual(f.sshReason, .hostKeyChanged)
        XCTAssertEqual(rig.server.offers.count, 1)
        control.invalidate()
    }

    func testWhatComesFromTheComputerIsCountedAndItsNameSaysWhereItIs() async throws {
        let rig = try await Rig()
        defer { rig.server.stop() }
        rig.server.answer(with: .script { _ in nil })
        let transport = rig.transport()
        XCTAssertEqual(transport.heard, 0)
        let socket = transport.controlSocket()
        socket.resume()
        await until { transport.heard > 0 }
        await until { rig.server.offers.count == 1 }
        XCTAssertFalse(transport.sharesTailnet, "127.0.0.1")
        transport.finish(closing: nil)
        for (host, expected) in [("desk.example.ts.net", true), ("desk.local", false)] {
            let place = SSHPlace(host: host, user: "u", socketPath: "/s")
            XCTAssertEqual(SSHTransport(place: place, key: SSHKey(P256.Signing.PrivateKey()), memory: SSHMemory(store: nil)).sharesTailnet, expected)
        }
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
