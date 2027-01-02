import XCTest
@testable import RexKit

/// What the connection log is told of the data sockets behind a pane that came on screen.
@MainActor
final class SocketTimesTests: XCTestCase {
    private func pass(_ time: Duration, _ s: TerminalStream) {
        let now = s.now() + time
        s.now = { now }
    }

    func testEachStepOfTheSocketHasItsTime() async {
        let link = FakeLink(), sink = StreamFenceTests.Sink()
        let (s, _) = makeStream(link: link, sink: sink), start = s.now()
        defer { s.stop() }
        link.held = ["data.connect"]
        link.plans = [.silent]
        s.start()
        let asked = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(asked)
        XCTAssertEqual(s.socketTimes.dialled, start)
        XCTAssertNil(s.socketTimes.hello)
        pass(.milliseconds(200), s)
        link.held = []
        link.release()
        let sent = await eventually { link.sockets[0].sent.count == 1 }
        XCTAssertTrue(sent)
        XCTAssertEqual(s.socketTimes.hello, start + .milliseconds(200))
        // The socket knows better: it was still opening.
        link.sockets[0].opened = start + .milliseconds(600)
        link.sockets[0].firstLeft = start + .milliseconds(601)
        pass(.milliseconds(600), s)
        link.sockets[0].push(FakeLink.welcome())
        await settle()
        pass(.milliseconds(50), s)
        link.sockets[0].push(Wire.opening)
        let down = await eventually { !s.isFenced }
        XCTAssertTrue(down)
        let t = s.socketTimes
        XCTAssertEqual([t.dialled, t.opened, t.hello, t.welcome, t.end].map { $0.map { ($0 - start) / .milliseconds(1) } },
                       [0, 600, 601, 800, 850])
        XCTAssertEqual(t.sockets, 1)
        XCTAssertTrue(t.early)
    }

    /// A ticket that comes after the early socket's age limit goes on a second one, whose times those are then.
    func testAnEarlySocketThatGrewTooOldIsASecondDial() async {
        let link = FakeLink(), sink = StreamFenceTests.Sink()
        let (s, _) = makeStream(link: link, sink: sink), start = s.now()
        defer { s.stop() }
        link.held = ["data.connect"]
        s.start()
        let asked = await eventually { link.waitingCount == 1 }
        XCTAssertTrue(asked)
        pass(EarlySocket.ageLimit, s)
        link.held = []
        link.release()
        let live = await eventually { sink.statuses.last == .live }
        XCTAssertTrue(live)
        XCTAssertEqual(s.socketTimes.sockets, 2)
        XCTAssertFalse(s.socketTimes.early)
        XCTAssertEqual(s.socketTimes.dialled, start + EarlySocket.ageLimit)
        s.forgetSockets()
        XCTAssertEqual(s.socketTimes.sockets, 0)
        XCTAssertNil(s.socketTimes.welcome)
    }
}

/// When a HELLO left: with the socket open, not while it still opens.
final class StreamSocketOpeningTests: XCTestCase {
    @MainActor
    func testAHelloLeavesAsTheSocketOpens() async throws {
        let server = try FakeRexServer()
        defer { server.stop() }
        server.opensAfter = 0.3
        let address = try await server.start()
        let transport = try XCTUnwrap(URLSessionTransport(address: address))
        defer { transport.finish(closing: nil) }
        let made = ContinuousClock.now, socket = transport.dataSocket("rex.data.terminal.v1")
        XCTAssertNil(socket.firstLeft)
        try await socket.send(Data([1]))
        let left = try XCTUnwrap(socket.firstLeft)
        XCTAssertGreaterThanOrEqual(left - made, .milliseconds(300))
        XCTAssertLessThanOrEqual(left, .now)
        try await socket.send(Data([2]))
        XCTAssertEqual(socket.firstLeft, left, "the first message's")
        socket.close()
        XCTAssertFalse(socket.provedUnsent)
    }

    /// It opens, and the server ends it before it has anything to send.
    @MainActor
    func testASocketThatEndedTakesNoHello() async throws {
        let server = try FakeRexServer()
        defer { server.stop() }
        let address = try await server.start()
        let transport = try XCTUnwrap(URLSessionTransport(address: address))
        defer { transport.finish(closing: nil) }
        let socket = transport.dataSocket("rex.data.terminal.v1")
        let opened = await eventually { socket.opened != nil }
        XCTAssertTrue(opened)
        XCTAssertFalse(socket.provedUnsent, "one could still leave")
        server.dropAll()
        do { _ = try await socket.receive(); XCTFail("it has no message") } catch {}
        // URLSession tells of the end on a queue of its own.
        _ = await eventually { socket.provedUnsent }
        do { try await socket.send(Data([1])); XCTFail("it was sent") } catch {}
        XCTAssertNil(socket.firstLeft)
        XCTAssertTrue(socket.provedUnsent)
    }

    @MainActor
    func testAClosedSocketNeverOpens() async throws {
        let server = try FakeRexServer()
        defer { server.stop() }
        server.opensAfter = 30
        let address = try await server.start()
        let transport = try XCTUnwrap(URLSessionTransport(address: address))
        defer { transport.finish(closing: nil) }
        let socket = transport.dataSocket("rex.data.terminal.v1")
        let sent = Task { try await socket.send(Data([1])) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(socket.provedUnsent, "it waits for the opening")
        socket.close()
        XCTAssertTrue(socket.provedUnsent)
        do { try await sent.value; XCTFail("it was sent") } catch {}
        XCTAssertNil(socket.firstLeft)
    }

    /// Nobody listens there. Who waits for the HELLO to leave hears of it from the socket, not from a deadline.
    @MainActor
    func testASocketThatCannotOpenFailsItsHello() async throws {
        let server = try FakeRexServer()
        let address = try await server.start()
        server.stop()
        let transport = try XCTUnwrap(URLSessionTransport(address: address))
        defer { transport.finish(closing: nil) }
        let socket = transport.dataSocket("rex.data.terminal.v1"), ended = expectation(description: "the HELLO failed")
        Task {
            do { try await socket.send(Data([1])) } catch { ended.fulfill() }
        }
        await fulfillment(of: [ended], timeout: 10)
        XCTAssertNil(socket.firstLeft)
    }
}
