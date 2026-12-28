import Network
import XCTest

/// The tests' own listeners never keep a test waiting: they say what state they are in.
final class ListenerStuckTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.listener-stuck")

    /// With a connection handler, without which none starts.
    private func listener(on port: NWEndpoint.Port = .any) throws -> NWListener {
        let l = try NWListener(using: .tcp, on: port)
        l.newConnectionHandler = { $0.cancel() }
        return l
    }

    private func stuck(_ wait: () async throws -> Void) async -> ListenerStuck? {
        do { try await wait() } catch { return error as? ListenerStuck }
        return nil
    }

    func testAListenerThatCannotListenFailsWithItsState() async throws {
        let first = try listener()
        let number = try await first.listen(on: queue)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: number))
        let second = try listener(on: port)
        let error = await stuck { _ = try await second.listen(on: self.queue) }
        XCTAssertTrue(try XCTUnwrap(error).description.contains("not ready: "), "\(error!)")
        second.cancel()
        try await first.end(on: queue)
    }

    /// Already cancelled, it tells no state any more: the limit ends the wait.
    func testAListenerThatSaysNothingEndsAtTheLimit() async throws {
        let quiet = try listener()
        _ = try await quiet.listen(on: queue)
        try await quiet.end(on: queue)
        let error = await stuck { try await quiet.end(on: self.queue, limit: 0.2) }
        XCTAssertEqual(error?.description, "the test's listener is not cancelled: cancelled after 0 s")
    }
}
