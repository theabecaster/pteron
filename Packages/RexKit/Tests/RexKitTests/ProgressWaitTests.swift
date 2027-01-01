import XCTest
@testable import RexKit

/// Deadlines that start again while bytes come on a connection that sockets share, and end where
/// they always did without them.
@MainActor
final class ProgressWaitTests: XCTestCase {
    private let client = ClientInfo(name: "test", version: "0", label: "test")

    func testAConnectWithBytesAndNoWelcomeEndsAtThirtySecondsAndASilentOneAtItsDeadline() async {
        for (cellular, comes, ends) in [(false, true, 30.0), (true, true, 30.0), (false, false, 10.0), (true, false, 15.0)] {
            let clock = FakeControlClock(), sockets = FakeControlSockets()
            clock.yields = 20
            let control = RexControl(address: "ssh://someone@desk", client: client, clock: clock, transport: sockets, random: { 0.5 })
            control.pathChanged(satisfied: true, expensive: cellular, interfaceChanged: false)
            let connecting = Task { @MainActor in try? await control.connect() }
            await pump()
            var waited = 0.0
            while control.state == .connecting, waited < 100 {
                if comes { sockets.heard += 1 }
                await clock.advance(by: 1)
                waited += 1
            }
            XCTAssertEqual(waited, ends, "cellular \(cellular), bytes \(comes)")
            XCTAssertEqual(sockets.count, 1)
            await connecting.value
            control.disconnect()
        }
    }

    /// Cellular is reported after the dial: the wait is as if it had been known then, with bytes that come all
    /// along, that come only after the plain deadline, and that never come.
    func testCellularReportedAfterTheDialMovesTheDeadlineAndNotTheCap() async {
        for (from, ends) in [(0.0, 30.0), (11, 30), (100, 15)] {
            let clock = FakeControlClock(), sockets = FakeControlSockets()
            clock.yields = 20
            let control = RexControl(address: "ssh://someone@desk", client: client, clock: clock, transport: sockets, random: { 0.5 })
            control.startConnecting()
            control.pathChanged(satisfied: true, expensive: true, interfaceChanged: false)
            await pump()
            var waited = 0.0
            while control.state == .connecting, waited < 100 {
                if waited >= from { sockets.heard += 1 }
                await clock.advance(by: 1)
                waited += 1
            }
            XCTAssertEqual(waited, ends, "bytes from \(from) s on")
            XCTAssertEqual(sockets.count, 1)
            control.disconnect()
        }
    }

    /// A pane's and a file's handshake: both wait on a `HandshakeClock`.
    func testADataHandshakeWithBytesAndNoWelcomeEndsAtSixtySeconds() async {
        for (comes, waits) in [(true, 6), (false, 1)] {
            let sockets = FakeControlSockets()
            let control = RexControl(address: "ssh://someone@desk", client: client, clock: FakeControlClock(), transport: sockets)
            let socket = FakeSocket(.silent)
            var asked: [Duration] = []
            do {
                _ = try await socket.handshake(Data([1]), within: control.dataHandshakeWait, sleep: {
                    asked.append($0)
                    if comes { sockets.heard += 1 }
                    await pump(5)
                })
                XCTFail("a handshake with no answer ended well")
            } catch {
                XCTAssertTrue(error is HandshakeTimeout)
            }
            XCTAssertEqual(asked, Array(repeating: .seconds(10), count: waits))
            XCTAssertTrue(socket.aborted)
        }
    }

    /// As the connection's own: a launch hands a HELLO over before the phone's path is reported.
    func testADataHandshakeHasTheLongerDeadlineOfAPathThatIsReportedAsCellular() async {
        let control = RexControl(address: "https://desk.example.ts.net", client: client, clock: FakeControlClock(), transport: FakeControlSockets())
        var asked: [Duration] = []
        _ = try? await FakeSocket(.silent).handshake(Data([1]), within: control.dataHandshakeWait, sleep: {
            asked.append($0)
            control.pathChanged(satisfied: true, expensive: true, interfaceChanged: false)
            await pump(5)
        })
        XCTAssertEqual(asked, [.seconds(10), .seconds(5)])
    }

    func testATunnelsHandshakeIsRenewedByBytesUpToItsCap() async throws {
        for (comes, least, most) in [(true, 0.4, 5.0), (false, 0.1, 0.35)] {
            let sockets = FakeControlSockets()
            let session = TunnelSession(dialer: Dialer(), handshakeDeadline: { 9 }, gate: { true })
            session.handshakeWait = { ProgressWait(seconds: 0.1, cap: 0.4) {
                if comes { sockets.heard += 1 }
                return sockets.heard
            } }
            let began = ContinuousClock.now
            do {
                _ = try await session.open(ticket: "AAECAwQFBgcICQoLDA0ODw")
                XCTFail("a connection with no welcome opened")
            } catch {}
            let took = ContinuousClock.now - began
            XCTAssertGreaterThanOrEqual(took, .seconds(least - 0.01))
            XCTAssertLessThan(took, .seconds(most))
        }
    }

    func testAnIdentitysTimeStartsAtTheWelcomeOnceTheComputerAnswered() async throws {
        let sockets = FakeControlSockets()
        sockets.heard = 1
        let control = RexControl(address: "ssh://someone@desk", client: client, clock: FakeControlClock(), transport: sockets)
        let reading = Task { @MainActor in try await ServerPreview.read(control, timeout: 0.3) }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(control.state, .connecting, "its time is over and the sign-in goes on")
        sockets.last.welcome()
        await pump()
        XCTAssertEqual(control.state, .connected)
        let began = ContinuousClock.now
        let identity = try await reading.value
        XCTAssertNil(identity, "no reply in time")
        XCTAssertGreaterThan(ContinuousClock.now - began, .milliseconds(150))
    }

    /// Sockets that never answer until they are dropped.
    private struct Dialer: TunnelDialer {
        func dial() -> any TunnelSocket { Silent() }
        func abortAll() {}
        func invalidate() {}
    }

    private final class Silent: TunnelSocket, @unchecked Sendable {
        // `@unchecked`: the stream and its continuation may be used from any thread.
        private let (stream, end) = AsyncStream.makeStream(of: Never.self)
        var closeCode: Int { 0 }
        func send(_ data: Data) async throws {}
        func receive() async throws -> Data? {
            for await _ in stream {}
            throw URLError(.networkConnectionLost)
        }
        func ping() async throws {}
        func close() { end.finish() }
        func abort() { end.finish() }
    }
}
