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
    func testTheSampleComputerHasNoTunnels() {
        let control = RexControl(sample: SampleRex(timeScale: 0), client: client)
        XCTAssertTrue(control.hasValidAddress)
        XCTAssertNil(control.makeTunnelSession())
    }
}
