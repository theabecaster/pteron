import Foundation
@testable import RexKit

/// The app on a weak link, as far as RexKit goes: one computer's connection, its panes, and the
/// sync that follows every welcome.
@MainActor
final class WeakRig {
    /// A pane, and what its screen was told, with the times.
    @MainActor
    final class Pane: TerminalSink {
        let stream: TerminalStream
        private let clock: FakeControlClock
        private(set) var statuses: [TerminalStream.Status] = []
        /// What the person was told of input that was dropped.
        private(set) var notices: [TerminalStream.Notice] = []
        private(set) var snapshotsBegun = 0
        private(set) var snapshotEnds: [Double] = []
        private(set) var fence: [(up: Bool, at: Double)] = []
        /// The program's output its screen was given.
        private(set) var fed = 0
        /// The waits of its socket's watch that run now.
        private(set) var watchWaits = 0
        /// Something came since the fence went up.
        private var moved = false
        /// What came drew the same screen again.
        var drawsTheSame = false

        init(_ rig: WeakRig, block: String) {
            clock = rig.clock
            stream = TerminalStream(control: rig.control, sessionID: "session:1", blockID: block)
            let clock = rig.clock, link = rig.link
            let sleep: @MainActor (Duration) async -> Void = { await clock.sleep(seconds: $0 / .seconds(1)) }
            stream.sleep = sleep
            stream.handshakeSleep = sleep
            stream.earlySleep = sleep
            // The stream can outlive its pane by a wait, and then finds nobody.
            stream.watchSleep = { [weak self] in
                self?.watchWaits += 1
                await sleep($0)
                self?.watchWaits -= 1
            }
            stream.now = { link.instant }
            stream.sink = self
            stream.onFenceNotice = { [weak self] in self?.notices.append($0) }
            stream.onActionFailed = { [weak self] in self?.notices.append($0) }
        }

        func streamReset(cols: Int, rows: Int) {}
        func streamSnapshot(_ text: String) {}
        func streamGhosttySnapshot(_ part: GhosttySnapshotPart) -> Bool {
            moved = true
            if case .begin = part { snapshotsBegun += 1 }
            if case .end(complete: true) = part { snapshotEnds.append(clock.now.timeIntervalSinceReferenceDate) }
            return true
        }
        func streamFeed(_ bytes: UnsafeBufferPointer<UInt8>) {
            fed += bytes.count
            moved = true
        }
        func streamResized(cols: Int, rows: Int, owner: String?) {}
        func streamTheme(_ theme: JSONObject) {}
        func streamExited(code: Int?) {}
        func streamStatus(_ status: TerminalStream.Status) { statuses.append(status) }
        func streamFence(_ up: Bool, screen: Bool) {
            fence.append((up, clock.now.timeIntervalSinceReferenceDate))
            if up { moved = false }
        }
        func streamShowsScreenItHeld() -> Bool { drawsTheSame || !moved }
    }

    let clock = FakeControlClock()
    let link: WeakLink
    let server: WeakRexServer
    let transport: WeakTransport
    let control: RexControl
    private(set) var panes: [Pane] = []
    var pane: Pane { panes[0] }
    /// When each attempt began, and when a connection that was up ended.
    private(set) var attempts: [Double] = []
    private(set) var drops: [Double] = []
    private(set) var connected: [Double] = []

    /// `expensive`: the phone says the path is cellular, which has the longer deadlines.
    init(_ kind: WeakTransport.Kind, _ shape: LinkShape, expensive: Bool = false) {
        clock.yields = 20
        link = WeakLink(clock: clock, shape: shape)
        server = WeakRexServer(clock: clock)
        transport = WeakTransport(kind, link: link, server: server)
        let clock = clock
        control = RexControl(address: "https://desk.example.ts.net", client: ClientInfo(name: "test", version: "0", label: "test"),
                             clock: clock, transport: transport, random: { 0.5 })
        control.snapshotTurns.sleep = { await clock.sleep(seconds: $0) }
        control.snapshotTurns.holdSleep = { await clock.sleep(seconds: $0) }
        control.pathChanged(satisfied: true, expensive: expensive, interfaceChanged: false)
        control.onAttempt = { [weak self] _ in if let self { attempts.append(time) } }
        var up = false
        control.onStateChange = { [weak self] state in
            guard let self else { return }
            if up, state != .connected { drops.append(time) }
            if !up, state == .connected { connected.append(time); sync() }
            up = state == .connected
        }
    }

    var time: Double { link.time }
    var policy: ReconnectPolicy { control.policy }

    /// The read of everything that follows each welcome, which attaches the panes' session.
    func sync() {
        Task { [control] in
            _ = try? await control.call("session.bootstrap", ["event_scope": "all", "attach_session_ids": ["session:1"]])
        }
    }

    /// Opens a pane.
    @discardableResult
    func open(_ block: String) -> Pane {
        let p = Pane(self, block: block)
        panes.append(p)
        p.stream.start()
        return p
    }

    /// Connects.
    func connect() async {
        Task { [control] in try? await control.connect() }
        await clock.advance(by: 0)
    }

    /// Connected and at rest, with so many panes on screen, each with a history of so many bytes.
    /// That happens on a good link: the weak one begins afterwards.
    func start(history: Int, panes count: Int = 1) async {
        let shape = link.shape
        link.shape = .good
        defer { link.shape = shape }
        await connect()
        await until(60) { self.control.state == .connected }
        server.snapshotBytes = history
        for i in 1...count {
            open("block:\(i)")
            await until(60) { !self.panes[i - 1].stream.isFenced }
        }
        await clock.advance(by: 10)
    }

    /// At rest on this link, and its round trip is known: `start` ran on a better one, whose measure says
    /// nothing of this one.
    func measured(history: Int = 1000, panes count: Int = 1) async {
        await start(history: history, panes: count)
        control.pathChanged(satisfied: true, expensive: control.onExpensivePath, interfaceChanged: true)
        await clock.advance(by: link.shape.roundTrip + 1)
        for p in panes { p.stream.wake() }
        await until(20) { panes.allSatisfy { $0.stream.isCurrent } }
        await clock.advance(by: 5)
    }

    /// The data sockets that carried this pane's streams, in order.
    func sockets(of pane: Pane) -> [WeakSocket] { transport.panes.filter { $0.block == pane.stream.blockID } }

    /// Lets time pass until `done`, for so many seconds at most. True when it was.
    @discardableResult
    func until(_ limit: Double, step: Double = 0.1, _ done: () -> Bool) async -> Bool {
        let end = time + limit
        while !done(), time < end { await clock.advance(by: step) }
        return done()
    }

    func stop() async {
        for p in panes { p.stream.stop() }
        control.disconnect()
        await pump(20)
    }
}
