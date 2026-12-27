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

    /// The gate is the connection's, not the transport's: this transport would make any socket.
    func testNoDataSocketIsAskedOfTheTransportWithoutTheWelcomeOrInTheBackground() async throws {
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

    /// `invalidate()` hands over the socket it has just closed, once; `disconnect()` frees nothing,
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
        XCTAssertTrue(sockets.finished.first.flatMap { $0 } === sockets.last)
        XCTAssertEqual(sockets.last.closedWith, .normalClosure)
    }

    /// The sample computer has nothing to dial through, and its address is never dialled.
    func testTheSampleComputerHasNoTunnels() {
        let control = RexControl(sample: SampleRex(timeScale: 0), client: client)
        XCTAssertTrue(control.hasValidAddress)
        XCTAssertNil(control.makeTunnelSession())
    }
}
