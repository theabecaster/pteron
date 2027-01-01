import XCTest
@testable import RexKit

/// A WebSocket's `send` that the system never answers ends with its socket.
@MainActor
final class SendWaitTests: XCTestCase {
    private struct Lost: Error {}

    /// Calls `send` and keeps what it hands over, as a system would that never calls it.
    private func begin(_ sends: SendWaits, _ handler: @escaping @MainActor (@escaping @Sendable ((any Error)?) -> Void) -> Void) -> Task<Void, any Error> {
        Task { @MainActor in try await sends.wait { handler($0) } }
    }

    func testTheEndOfTheSocketEndsEverySend() async {
        let sends = SendWaits()
        var held: [@Sendable ((any Error)?) -> Void] = []
        let first = begin(sends) { held.append($0) }, second = begin(sends) { held.append($0) }
        let both = await eventually { held.count == 2 }
        XCTAssertTrue(both)
        sends.end()
        for task in [first, second] {
            let result = await task.result
            XCTAssertThrowsError(try result.get())
        }
        // The system's own word comes late, and twice.
        held[0](nil)
        held[0](Lost())
    }

    func testASendAnswersOnceAndNothingLeavesAfterTheEnd() async throws {
        let sends = SendWaits()
        try await sends.wait { $0(nil) }
        let failed = await begin(sends) { $0(Lost()) }.result
        XCTAssertThrowsError(try failed.get()) { XCTAssertTrue($0 is Lost) }
        sends.end()
        var left = false
        let late = await begin(sends) { _ in left = true }.result
        XCTAssertThrowsError(try late.get())
        XCTAssertFalse(left)
    }
}
