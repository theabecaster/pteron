import Foundation

/// The sample computer: a Rex server made up inside the app, for trying the app without a
/// computer of one's own. It speaks the control API and the terminal data stream as Rex does,
/// over sockets that never touch the network, so the app's ordinary connection, streams, input
/// queue and fence all run against it unchanged.
///
/// ## Making a connection
///
///     let sample = SampleRex()
///     let control = RexControl(sample: sample, client: clientInfo, governor: governor)
///     try await control.connect()   // as for any server; it connects at once and always answers
///
/// `SampleRex.address` (`https://sample.invalid`) is the address the connection reports; it is
/// never dialled. Keep one `SampleRex` for as long as the sample computer is in the app: its
/// sessions live in it, and every `RexControl` made from it sees the same ones.
///
/// ## What it holds
///
/// Three sessions of a made-up TypeScript project, in this order:
/// - `web-app`: tabs `filters` (an agent at work, then a question with three choices),
///   `dev` (a dev server's log beside a shell) and `tests` (an agent that is done);
/// - `api`: tabs `auth` (an agent that needs permission) and `shell`;
/// - `notes`: one tab, `shell`.
///
/// `sessions` lists them with their tabs and panes; `find(session:tab:)` gives one tab. The
/// agents' status is a program status record with `app` "Agent": `blocked` with `kind`
/// "question" or "permission" while they wait, `working` while they work, `done` when done.
/// The server reports platform `unknown`, so the app treats it as a computer of no system it
/// knows. Ids are fixed for a fresh sample (`session:1`, `window:2`, `block:3`, …) and change on
/// `reset()`: read them from `sessions` rather than writing them down. The user can make, split, close, rename and
/// move sessions, tabs and panes; new panes run the sample shell.
///
/// ## Reset and stop
///
/// - `reset()` puts the content back as it started, under new ids. Connections stay open;
///   they get `session_destroyed` for each old session and `session_created` for each new
///   one. Streams of the old panes end as a closed pane's do.
/// - `stopAll()` ends every connection and stream and every timer, and keeps the content.
///   Call it when the sample computer is removed, after stopping its `RexControl`.
/// - `isIdle` is true when no timer of the sample runs.
///
/// Nothing runs while nothing is watched: an agent's spinner ticks (10 times a second) only
/// while its pane's data socket is open. Input to a pane nobody streams plays its script to the
/// end at once.
@_spi(Sample)
@MainActor
public final class SampleRex {
    /// The address a sample connection reports. `.invalid` is reserved: it never resolves.
    public nonisolated static let address = "https://sample.invalid"

    let world: SampleWorld

    public convenience init() { self.init(timeScale: 1) }

    /// `timeScale` shortens every wait of the sample (spinners, scripts), for tests.
    init(timeScale: Double) { world = SampleWorld(timeScale: timeScale) }

    /// A tab of the sample, with the ids the control API uses.
    public struct Tab: Equatable, Sendable {
        public var sessionID: String
        public var sessionLabel: String
        public var windowID: String
        public var label: String
        /// The tab's panes, in layout order.
        public var blockIDs: [String]
    }

    /// Every tab, session by session, in order.
    public var sessions: [Tab] {
        world.sessions.flatMap { s in
            s.windows.map { Tab(sessionID: s.id, sessionLabel: s.label, windowID: $0.id, label: $0.label, blockIDs: $0.blocks) }
        }
    }

    /// The first tab labelled `tab` in the first session labelled `session`.
    public func find(session: String, tab: String) -> Tab? {
        sessions.first { $0.sessionLabel == session && $0.label == tab }
    }

    /// Back to the content the sample starts with, under new ids; connections stay open.
    public func reset() { world.reset() }

    /// Ends every connection, stream and timer. The content stays.
    public func stopAll() { world.stopAll() }

    /// True when no timer of the sample runs.
    public var isIdle: Bool { world.isIdle }
}

extension RexControl {
    /// A connection to the sample computer. It behaves as a connection to any server, and none
    /// of its sockets, control or data, touch the network.
    @_spi(Sample)
    public convenience init(sample: SampleRex, client: ClientInfo, governor: ReconnectGovernor? = nil) {
        self.init(address: SampleRex.address, client: client, clock: SystemControlClock(),
                  transport: SampleTransport(world: sample.world), governor: governor)
    }
}

/// The sample computer's sockets, straight to its world. It offers no tunnels (`SampleWire`), and
/// there is nothing to free when a connection ends.
@MainActor
final class SampleTransport: RexTransport {
    private let world: SampleWorld

    init(world: SampleWorld) { self.world = world }

    func controlSocket() -> any ControlSocket { world.makeControlSocket() }
    func dataSocket(_ subprotocol: String) -> any StreamSocket { world.makeDataSocket() }
    func tunnelSession(handshakeDeadline: @escaping @MainActor @Sendable () -> Double,
                       gate: @escaping @MainActor @Sendable () -> Bool) -> TunnelSession? { nil }
    func finish(closing: (any ControlSocket)?) {}
}
