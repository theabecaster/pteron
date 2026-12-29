import XCTest
@_spi(Sample) @testable import RexKit

/// The seam between a connection and what makes its sockets (`RexTransport`): what the real one
/// asks the server for, and that the connection's rules hold above it, whoever makes the sockets.
@MainActor
final class RexTransportTests: XCTestCase {
    private let client = ClientInfo(name: "test", version: "0", label: "test")

    private func connected(_ sockets: FakeControlSockets) async -> RexControl {
        let control = RexControl(address: "https://desk.example.ts.net", client: client,
                                 clock: FakeControlClock(), transport: sockets, random: { 0.5 })
        Task { @MainActor in try? await control.connect() }
        await pump()
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
        return control
    }

    func testTheRealTransportAsksForRexsControlEndpointAndLeavesTheSocketToBeResumed() throws {
        let transport = try XCTUnwrap(URLSessionTransport(address: "https://desk.example.ts.net:8443/x?y"))
        let task = try XCTUnwrap(transport.controlSocket() as? URLSessionWebSocketTask)
        // URLSession writes a `wss:` task's request as `https:`.
        XCTAssertEqual(task.originalRequest?.url?.absoluteString, "https://desk.example.ts.net:8443/api/control")
        XCTAssertEqual(task.originalRequest?.value(forHTTPHeaderField: "Sec-WebSocket-Protocol"), "rex.control.v1")
        XCTAssertEqual(task.state, .suspended)
        transport.finish(closing: nil)
    }

    /// A terminal's and a file's, as `openDataSocket` gets them: Rex's data endpoint, the
    /// subprotocol asked for, messages up to 1 MiB, and already opening. Nothing listens there.
    func testTheRealTransportOpensDataSocketsOnRexsDataEndpointWithTheirSubprotocol() throws {
        let transport = try XCTUnwrap(URLSessionTransport(address: "http://127.0.0.1:9"))
        for subprotocol in ["rex.data.terminal.v1", BytesStream.subprotocol] {
            let socket = try XCTUnwrap(transport.dataSocket(subprotocol) as? URLSessionStreamSocket)
            XCTAssertEqual(socket.task.originalRequest?.url?.absoluteString, "http://127.0.0.1:9/api/data")
            XCTAssertEqual(socket.task.originalRequest?.value(forHTTPHeaderField: "Sec-WebSocket-Protocol"), subprotocol)
            XCTAssertEqual(socket.task.maximumMessageSize, 1 << 20)
            XCTAssertNotEqual(socket.task.state, .suspended, "resumed")
            socket.abort()
        }
        transport.finish(closing: nil)
    }

    func testAnAddressThatIsNoneMakesNoSocketOfAnyKind() async {
        XCTAssertNil(URLSessionTransport(address: "not a url"))
        let control = RexControl(address: "", client: client)
        XCTAssertFalse(control.hasValidAddress)
        XCTAssertNil(control.makeTunnelSession())
        XCTAssertThrowsError(try control.openDataSocket(subprotocol: BytesStream.subprotocol)) {
            XCTAssertEqual(($0 as? RexError)?.message, "invalid server address")
        }
        control.invalidate()
    }

    /// The gate is the connection's, not the transport's: this transport would make any socket. A
    /// file's socket passes in the background: a send the user started goes on.
    func testTheGateAsksTheTransportForNothingBeforeTheWelcomeAndOnlyForAFilesSocketInTheBackground() async throws {
        let sockets = FakeControlSockets()
        let control = RexControl(address: "https://desk.example.ts.net", client: client,
                                 clock: FakeControlClock(), transport: sockets, random: { 0.5 })
        Task { @MainActor in try? await control.connect() }
        await pump()
        XCTAssertThrowsError(try control.openDataSocket(subprotocol: BytesStream.subprotocol), "no welcome yet")
        sockets.last.welcome()
        await pump()
        control.enteredBackground()
        XCTAssertThrowsError(try control.openDataSocket(subprotocol: "rex.data.terminal.v1"), "in the background")
        XCTAssertTrue(sockets.data.isEmpty)
        _ = try control.openDataSocket(subprotocol: BytesStream.subprotocol)
        XCTAssertEqual(sockets.data.map(\.subprotocol), [BytesStream.subprotocol])
        control.disconnect()
    }

    /// Every data socket is dropped with no close frame, so its stream can RESUME.
    func testADeadControlSocketDropsTheDataSocketsTheTransportMade() async throws {
        let sockets = FakeControlSockets()
        let control = await connected(sockets)
        _ = try control.openDataSocket(subprotocol: "rex.data.terminal.v1")
        _ = try control.openDataSocket(subprotocol: BytesStream.subprotocol)
        XCTAssertEqual(sockets.data.map(\.subprotocol), ["rex.data.terminal.v1", BytesStream.subprotocol])
        control.dropForTesting(unreachable: true)
        await pump()
        XCTAssertTrue(sockets.data.allSatisfy { $0.socket.aborted && !$0.socket.closed })
        control.disconnect()
    }

    /// `invalidate()` hands over the socket, once, with its close frame already asked for: freed
    /// before that, the server would see a client that vanished. `disconnect()` frees nothing,
    /// since the connection may be used again.
    func testOnlyInvalidateFinishesTheTransport() async {
        let sockets = FakeControlSockets()
        let control = await connected(sockets)
        control.disconnect()
        XCTAssertTrue(sockets.finished.isEmpty)
        Task { @MainActor in try? await control.connect() }
        await pump()
        control.invalidate()
        XCTAssertEqual(sockets.finished.count, 1)
        XCTAssertTrue(sockets.finished.first?.closing === sockets.last)
        XCTAssertEqual(sockets.finished.first?.closedWith, .normalClosure, "closed before it was handed over")
    }

    /// The sample computer has nothing to dial through, and its address is never dialled.
    /// What only the person can mend: nothing is dialled for the first attempt, a tap on the
    /// computer or a change of network, and none of them counts as an attempt. Try Again tells
    /// the transport first, which may then let one through.
    func testAStandstillDialsNothingUntilThePersonAsksAgain() async {
        let sockets = FakeControlSockets(), clock = FakeControlClock()
        let refused = ConnectionFailure(domain: ConnectionFailure.sshDomain, code: ConnectionFailure.SSHReason.signInRefused.rawValue, message: "x")
        sockets.standstill = NSError(domain: refused.domain, code: refused.code)
        let control = RexControl(address: "ssh://someone@desk", client: client, clock: clock, transport: sockets, random: { 0.5 })
        var attempts = 0
        control.onAttempt = { _ in attempts += 1 }
        // Not awaited: without the standstill it would wait for a welcome that never comes.
        var why: (any Error)?
        let connecting = Task { @MainActor in do { try await control.connect() } catch { why = error } }
        defer { connecting.cancel() }
        clock.yields = 20
        await pump()
        XCTAssertEqual((why as? ConnectionFailure)?.sshReason, .signInRefused)
        XCTAssertTrue(control.retryStopped)
        guard sockets.count == 0 else { return control.disconnect() }
        await clock.advance(by: 3600)
        control.kick(.user)
        await pump()
        control.kick(.network)
        await clock.advance(by: 3600)
        XCTAssertEqual([sockets.count, attempts, sockets.asked], [0, 0, 0])
        XCTAssertTrue(control.retryStopped)

        sockets.onAsk = { sockets.standstill = nil }
        control.tryAgain()
        await pump()
        XCTAssertEqual([sockets.count, attempts, sockets.asked], [1, 1, 1])
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
        control.disconnect()
    }

    /// The pong is behind other bytes of the connection it shares: while they come the computer is
    /// there, up to a limit. With silence the wait ends when it always did.
    func testAPongIsWaitedForWhileOtherBytesCome() async {
        for (comes, ends) in [(true, 60.0), (false, 10.0)] {
            let sockets = FakeControlSockets(), clock = FakeControlClock()
            clock.yields = 20
            sockets.heard = 1   // the welcome came over the shared connection
            let control = RexControl(address: "ssh://someone@desk", client: client, clock: clock, transport: sockets, random: { 0.5 })
            let connecting = Task { @MainActor in try? await control.connect() }
            await pump()
            sockets.last.welcome()
            await connecting.value
            await clock.advance(by: 30)   // the keepalive's ping
            var waited = 0.0
            while control.state == .connected, waited < 200 {
                if comes { sockets.heard += 1 }
                await clock.advance(by: 1)
                waited += 1
            }
            XCTAssertEqual(waited, ends, accuracy: 1, "bytes come: \(comes)")
            control.disconnect()
        }
    }

    func testTheSampleComputerHasNoTunnels() {
        let control = RexControl(sample: SampleRex(timeScale: 0), client: client)
        XCTAssertTrue(control.hasValidAddress)
        XCTAssertNil(control.makeTunnelSession())
    }
}
