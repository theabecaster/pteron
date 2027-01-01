import XCTest
@testable import RexKit

/// The control connection on one bar of mobile data (`WeakScenarios`): a slow one lives, a dead
/// one is found.
@MainActor
final class WeakControlTests: XCTestCase {
    private typealias S = WeakScenarios

    private func plainDeadline(_ c: WeakScenarios.Case) -> Double { ReconnectPolicy.standard.pongDeadline(expensive: c.expensive) }

    /// W1: a ping behind a 180 KB reply, beside a pane's 300 KB of history.
    func testALargeReplyBesideASnapshotKeepsTheConnection() async {
        for c in S.sockets + S.channels {
            for loss in [0, 0.08] {
                // Over SSH the pong is behind both. With the losses 480 KB take the whole minute
                // that any wait has, so there the history is shorter.
                let history = c.kind == .channels && loss > 0 ? 250_000 : 300_000
                let f = await S.longReply(c.losing(loss), history: history, for: 90)
                XCTAssertEqual(f.drops, [], "\(c), loss \(loss)")
                XCTAssertEqual(f.attempts, [], "\(c), loss \(loss)")
                XCTAssertGreaterThan(f.firstPong ?? 0, plainDeadline(c), "\(c), loss \(loss): the pong proves nothing if it was in time")
                // Its snapshot comes in messages of eight seconds each, and longer beside the reply.
                XCTAssertEqual(f.panes[0].sockets, 2, "\(c), loss \(loss): the one before the snapshot, and the snapshot's")
                XCTAssertEqual(f.resumes, 0, "\(c), loss \(loss)")
                XCTAssertEqual(f.panes[0].snapshotEnds.count, 1, "\(c), loss \(loss)")
                XCTAssertFalse(f.panes[0].pings.contains { $0.sent < f.panes[0].snapshotEnds[0] }, "\(c), loss \(loss): nobody asks a pane that is still loading")
                XCTAssertEqual(f.panes[0].pings.count, 1, "\(c), loss \(loss)")
            }
        }
    }

    /// W2: the computer goes silent in the middle of it. The attempts keep the policy's times.
    func testAComputerThatFallsSilentInALargeReplyIsFoundAndAskedAsEver() async {
        let policy = ReconnectPolicy.standard
        for c in S.sockets + S.channels {
            let f = await S.longReply(c, silentAfter: 6, for: 250)
            guard let drop = f.drops.first, f.drops.count == 1 else { XCTFail("\(c): \(f.drops)"); continue }
            // What was on its way as the silence began still arrives, 0.7 s later. Over SSH the wait
            // is renewed by whole deadlines, so on a costly path it can take one more.
            XCTAssertLessThanOrEqual(drop, c.kind == .channels ? 6 + 0.7 + 2 * plainDeadline(c) : 6 + 0.7 + 33, "\(c)")
            let gives = policy.connectDeadline(expensive: c.expensive)
            let first = drop + policy.delay(step: 1)
            let second = first + gives + policy.delay(step: 2)
            let expected = [first, second, second + gives + policy.delay(step: 3)]
            XCTAssertEqual(f.attempts.count, expected.count, "\(c): \(f.attempts)")
            for (at, want) in zip(f.attempts, expected) { XCTAssertEqual(at, want, accuracy: 0.01, "\(c)") }
        }
    }

    /// W3: nothing more comes on the control socket while its pane is busy.
    func testAStuckControlSocketBesideABusyPaneIsGivenUpAtThirtySeconds() async {
        for c in S.sockets {
            let f = await S.stuckControl(c)
            guard let drop = f.drops.first else { XCTFail("\(c): never given up"); continue }
            XCTAssertGreaterThanOrEqual(drop, 30, "\(c)")
            XCTAssertLessThanOrEqual(drop, 33, "\(c)")
            XCTAssertEqual(f.attempts.first ?? 0, drop + ReconnectPolicy.standard.delay(step: 1), accuracy: 0.01, "\(c)")
        }
    }

    /// W6: SSH's nine round trips to the first welcome, and a pane that opens behind 96 KiB.
    func testAnSSHConnectAndAPaneBehindABurstEachTakeOneTry() async {
        for c in S.channels {
            let first = await S.firstConnect(c)
            XCTAssertEqual(first.attempts, [0], "\(c)")
            XCTAssertEqual(first.drops, [], "\(c)")
            XCTAssertGreaterThan(first.welcomed.first ?? 0, 10, "\(c): later than the plain deadline")
            let second = await S.openBesideABurst(c)
            XCTAssertEqual(second.attempts, [], "\(c)")
            XCTAssertEqual(second.panes.map(\.sockets), [1, 1], "\(c)")
            // The ticket comes behind the burst, when the socket opened beside its request is too
            // old for a HELLO (`EarlySocket`). It goes on a new one, and nothing else is tried.
            XCTAssertEqual(second.calls.filter { $0.method == "data.connect" }.count, 1, "\(c)")
            XCTAssertEqual(second.dataSockets, 2, "\(c)")
            XCTAssertFalse(second.panes[1].failed, "\(c)")
            XCTAssertTrue(second.panes[1].live, "\(c)")
        }
    }

    /// W4: back to the front, and the control pong is lost once.
    func testAReturnWhosePongIsLostOnceKeepsTheConnection() async {
        for c in S.sockets {
            let f = await S.comeBack(c) { $0.transport.controls[0].flow.down.loseNext() }
            XCTAssertEqual(f.drops, [], "\(c)")
            XCTAssertEqual(f.attempts, [], "\(c)")
            XCTAssertGreaterThan(f.firstPong ?? 0, 2.5, "\(c)")
            XCTAssertLessThan(f.firstPong ?? 99, 10, "\(c)")
        }
    }
}
