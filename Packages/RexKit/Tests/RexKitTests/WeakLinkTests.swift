import XCTest
@testable import RexKit

/// On a good link the weak-link rules change nothing: the same drops, attempts and pings, over
/// both transports. The scenarios on a weak link are in the test file of the part they prove.
@MainActor
final class WeakLinkTests: XCTestCase {
    private typealias S = WeakScenarios

    /// Runs a scenario over both transports.
    private func onAGoodLink(_ scenario: (S.Case) async -> S.Facts, _ check: (S.Facts, String) -> Void) async {
        for kind in [WeakTransport.Kind.sockets, .channels] {
            let c = S.Case(kind: kind, shape: .good)
            check(await scenario(c), "\(c)")
        }
    }

    /// Nothing dropped, nothing tried, and every ping was answered.
    private func undisturbed(_ f: S.Facts, pings: Int, _ c: String) {
        XCTAssertEqual(f.drops, [], c)
        XCTAssertEqual(f.attempts, [], c)
        XCTAssertEqual(f.pings.count, pings, c)
        XCTAssertFalse(f.pings.contains { $0.pong == nil }, c)
    }

    func testALongReplyBesideASnapshot() async {
        await onAGoodLink { await S.longReply($0, for: 150) } _: { f, c in
            undisturbed(f, pings: 3, c)
            XCTAssertEqual(f.snapshots, 0, c)
        }
    }

    /// A computer that says nothing is given up at the pong's deadline, and tried on schedule.
    func testAComputerThatGoesSilent() async {
        let p = ReconnectPolicy.standard
        let drop = p.pongDeadline
        var attempts = [drop + p.delay(step: 1)]
        for step in 2...3 { attempts.append(attempts.last! + p.connectDeadline + p.delay(step: step)) }
        await onAGoodLink { await S.silence($0, for: 400) } _: { f, c in
            assertTimes(f.drops, [drop], c)
            assertTimes(f.attempts, attempts, c)
            XCTAssertEqual(f.pings.count, 1, c)
        }
    }

    /// The control pong's one lost segment comes again inside the return's deadline.
    func testAReturnWhoseControlPongIsLostOnce() async {
        await onAGoodLink { await S.comeBack($0) { $0.transport.controls[0].flow.down.loseNext() } } _: { f, c in
            undisturbed(f, pings: 1, c)
            XCTAssertGreaterThan(f.firstPong ?? 0, 1, "\(c): it was lost")
            XCTAssertEqual(f.panes[0].sockets, 1, c)
        }
    }

    func testAReturnBehindThePanesOutput() async {
        await onAGoodLink { await S.comeBack($0) { $0.server.write(64 * 1024, in: "block:1") } } _: { f, c in
            undisturbed(f, pings: 1, c)
            XCTAssertEqual(f.panes[0].sockets, 1, c)
            XCTAssertEqual(f.panes[0].fence.map(\.up), [true, false], c)
        }
    }

    func testTheFirstConnectAndAPaneBehindABurst() async {
        await onAGoodLink { await S.firstConnect($0) } _: { f, c in
            assertTimes(f.attempts, [0], c)
            XCTAssertEqual(f.resumed, [false], c)
        }
        await onAGoodLink { await S.openBesideABurst($0) } _: { f, c in
            undisturbed(f, pings: 1, c)
            XCTAssertEqual(f.panes.map(\.sockets), [1, 1], c)
            XCTAssertFalse(f.panes[1].failed, c)
        }
    }

    private func assertTimes(_ got: [Double], _ want: [Double], _ c: String) {
        XCTAssertEqual(got.count, want.count, "\(c): \(got)")
        for (g, w) in zip(got, want) { XCTAssertEqual(g, w, accuracy: 0.001, c) }
    }
}
