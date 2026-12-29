import XCTest
@testable import RexKit

/// A return to the front on a weak link, to a pane whose program wrote meanwhile. The same on a good
/// link is in `WeakLinkTests`.
@MainActor
final class WeakReturnTests: XCTestCase {
    /// The pane's own pong is behind 64 KiB of its output, far past both of a return's waits. The
    /// socket is kept, and the fence stays up until that pong.
    func testAPaneCatchingUpAtAReturnKeepsItsSocketAndItsFence() async throws {
        for c in WeakScenarios.sockets + WeakScenarios.channels {
            let f = await WeakScenarios.comeBack(c) { $0.server.write(64 * 1024, in: "block:1") }
            XCTAssertEqual(f.drops, [], "\(c)")
            XCTAssertEqual(f.resumes, 0, "\(c)")
            let pane = f.panes[0]
            XCTAssertEqual(pane.sockets, 1, "\(c)")
            XCTAssertEqual(pane.pings.count, 1, "\(c)")
            let pong = try XCTUnwrap(pane.pings.first?.pong, "\(c)")
            XCTAssertGreaterThan(pong, 5, "\(c): the pong has to be late")
            XCTAssertEqual(pane.fence.map(\.up), [true, false], "\(c)")
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(pane.fence.last).at, pong, "\(c)")
        }
    }
}
