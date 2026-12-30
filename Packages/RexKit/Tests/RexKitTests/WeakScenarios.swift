import Foundation
@testable import RexKit

/// What one bar of mobile data does to a connection that is up: 700 ms each way and 8 KB/s, over
/// both transports, with the deadlines of Wi-Fi and those of a costly path. Every scenario begins
/// at rest, on a good link that then turns weak, except `firstConnect`. It runs once per case and
/// gives its `Facts`; what must hold is its test's to say.
@MainActor
enum WeakScenarios {
    typealias Kind = WeakTransport.Kind

    /// Where a scenario runs.
    struct Case: CustomStringConvertible {
        var kind: Kind
        var expensive = false
        var shape = LinkShape.weak

        var description: String { "\(kind), \(expensive ? "costly" : "Wi-Fi") deadlines" }
        func losing(_ share: Double) -> Case {
            var c = self
            c.shape = shape.losing(share)
            return c
        }
    }

    static let sockets = [Case(kind: .sockets), Case(kind: .sockets, expensive: true)]
    static let channels = [Case(kind: .channels), Case(kind: .channels, expensive: true)]

    /// What happened from the moment the scenario began. Times count from there.
    struct Facts {
        var drops: [Double]
        var attempts: [Double]
        /// Of each welcome: whether the client went on, and when it came.
        var resumed: [Bool]
        var welcomed: [Double]
        var snapshots: Int
        /// Data sockets asked for, those that never came to a stream included.
        var dataSockets: Int
        var resumes: Int
        /// The control sockets' pings: when each left, and its pong if one came.
        var pings: [(sent: Double, pong: Double?)]
        /// Of each pane: its sockets since it opened, its pings, when its fence rose and fell, and what it said.
        var panes: [Pane]
        var calls: [(method: String, at: Double)]

        struct Pane {
            var sockets: Int
            var pings: [(sent: Double, pong: Double?)]
            var fence: [(up: Bool, at: Double)]
            var snapshotEnds: [Double]
            var failed: Bool
            var live: Bool
        }

        /// When the first ping was answered, if it was.
        var firstPong: Double? { pings.first?.pong }
    }

    /// Runs `scenario` on a rig at rest and reads what came of it.
    static func facts(of rig: WeakRig, _ scenario: () async -> Void) async -> Facts {
        let t0 = rig.time, attempts = rig.attempts.count, drops = rig.drops.count, welcomes = rig.connected.count
        let snapshots = rig.server.snapshots, dataSockets = rig.transport.panes.count, resumes = rig.server.resumes, calls = rig.server.calls.count
        let fences = rig.panes.map(\.fence.count), ends = rig.panes.map(\.snapshotEnds.count), said = rig.panes.map(\.statuses.count)
        await scenario()
        func since(_ p: [(sent: Double, pong: Double?)]) -> [(sent: Double, pong: Double?)] {
            p.filter { $0.sent >= t0 }.map { ($0.sent - t0, $0.pong.map { $0 - t0 }) }
        }
        let panes = rig.panes.enumerated().map { i, p in
            let old = i < fences.count
            let sockets = rig.sockets(of: p)
            return Facts.Pane(sockets: sockets.count, pings: sockets.flatMap { since($0.pings) },
                              fence: p.fence.dropFirst(old ? fences[i] : 0).map { ($0.up, $0.at - t0) },
                              snapshotEnds: p.snapshotEnds.dropFirst(old ? ends[i] : 0).map { $0 - t0 },
                              failed: p.statuses.dropFirst(old ? said[i] : 0).contains { if case .failed = $0 { true } else { false } },
                              live: p.statuses.last == .live)
        }
        return Facts(drops: rig.drops.dropFirst(drops).map { $0 - t0 }, attempts: rig.attempts.dropFirst(attempts).map { $0 - t0 },
                     resumed: rig.server.welcomes.dropFirst(welcomes).map(\.resumed),
                     welcomed: rig.connected.dropFirst(welcomes).map { $0 - t0 },
                     snapshots: rig.server.snapshots - snapshots, dataSockets: rig.transport.panes.count - dataSockets, resumes: rig.server.resumes - resumes,
                     pings: rig.transport.controls.flatMap { since($0.pings) }, panes: panes,
                     calls: rig.server.calls.dropFirst(calls).map { ($0.method, $0.at - t0) })
    }

    /// The list of what New Tab can make, 180 KB, is asked for while a pane's 300 KB (`history`)
    /// arrives, and the connection is pinged in the same moment.
    static func longReply(_ c: Case, history: Int = 300_000, silentAfter: Double? = nil, for seconds: Double) async -> Facts {
        let rig = WeakRig(c.kind, c.shape, expensive: c.expensive)
        await rig.start(history: 0)
        rig.server.replyBytes["block_creator.list"] = 180_000
        rig.server.snapshotBytes = history
        rig.pane.stream.restart()
        await rig.until(20) { rig.server.snapshots == 2 }
        let f = await facts(of: rig) {
            Task { _ = try? await rig.control.call("block_creator.list") }
            // The ping leaves right behind the request.
            await pump(20)
            rig.control.checkLiveness()
            if let silentAfter { rig.clock.after(silentAfter) { rig.link.isOut = true } }
            await rig.clock.advance(by: seconds)
        }
        await rig.stop()
        return f
    }

    /// Ten seconds away, then back, with `atReturn` in the same moment.
    static func comeBack(_ c: Case, atReturn: (WeakRig) -> Void) async -> Facts {
        let rig = WeakRig(c.kind, c.shape, expensive: c.expensive)
        await rig.start(history: 20_000)
        rig.control.enteredBackground()
        await rig.clock.advance(by: 10)
        let f = await facts(of: rig) {
            atReturn(rig)
            // The pane's view hears of the return first, then the scene.
            rig.pane.stream.wake()
            rig.control.wake()
            await rig.clock.advance(by: 50)
        }
        await rig.stop()
        return f
    }

    /// The same while the pane's 150 KB of history arrives.
    static func comeBackInASnapshot(_ c: Case) async -> Facts {
        let rig = WeakRig(c.kind, c.shape, expensive: c.expensive)
        await rig.start(history: 0)
        rig.server.snapshotBytes = 150_000
        rig.pane.stream.restart()
        await rig.until(20) { rig.server.snapshots == 2 }
        await rig.clock.advance(by: 1)
        rig.control.enteredBackground()
        await rig.clock.advance(by: 1)
        let f = await facts(of: rig) {
            rig.pane.stream.wake()
            rig.control.wake()
            await rig.clock.advance(by: 50)
        }
        await rig.stop()
        return f
    }

    /// The first connect of all, on a link that is weak from the start.
    static func firstConnect(_ c: Case) async -> Facts {
        let rig = WeakRig(c.kind, c.shape, expensive: c.expensive)
        let f = await facts(of: rig) {
            await rig.connect()
            await rig.clock.advance(by: 60)
        }
        await rig.stop()
        return f
    }

    /// A second pane opens right after the first one wrote 96 KiB.
    static func openBesideABurst(_ c: Case) async -> Facts {
        let rig = WeakRig(c.kind, c.shape, expensive: c.expensive)
        await rig.start(history: 0)
        let f = await facts(of: rig) {
            rig.server.write(96 * 1024, in: "block:1")
            rig.open("block:2")
            await rig.clock.advance(by: 90)
        }
        await rig.stop()
        return f
    }

    /// Nothing more comes on the control socket, while the pane is busy.
    static func stuckControl(_ c: Case) async -> Facts {
        let rig = WeakRig(c.kind, c.shape, expensive: c.expensive)
        await rig.start(history: 20_000)
        let f = await facts(of: rig) {
            rig.transport.controls[0].flow.down.isStuck = true
            for i in 0..<120 { rig.clock.after(Double(i) / 2) { rig.server.write(600, in: "block:1") } }
            rig.control.checkLiveness()
            await rig.clock.advance(by: 100)
        }
        await rig.stop()
        return f
    }

    /// A computer goes silent while nothing is asked of it, and the connection is pinged.
    static func silence(_ c: Case, for seconds: Double) async -> Facts {
        let rig = WeakRig(c.kind, c.shape, expensive: c.expensive)
        await rig.start(history: 0)
        let f = await facts(of: rig) {
            rig.link.isOut = true
            rig.control.checkLiveness()
            await rig.clock.advance(by: seconds)
        }
        await rig.stop()
        return f
    }
}
