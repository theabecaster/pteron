import Foundation

/// Who this client is. Sent in the hello; Rex shows it in `rex client list`.
public struct ClientInfo: Sendable, Equatable {
    public var kind: String
    public var platform: String
    public var name: String
    public var version: String
    /// Shown next to the name. Rex caps labels at 64 bytes.
    public var label: String

    public init(kind: String = "app", platform: String = "ios", name: String, version: String, label: String) {
        self.kind = kind
        self.platform = platform
        self.name = name
        self.version = version
        self.label = label
    }
}

/// What asked for a connection attempt.
public enum AttemptTrigger: UInt8, Sendable, CaseIterable {
    /// `connect()`.
    case first = 1
    /// The backoff's wait ended.
    case backoff
    /// The user asked: Try Again, or opening the server or one of its sessions.
    case user
    /// The phone's network changed.
    case network
    /// The app came back to the foreground.
    case foreground
    /// Another server connected, so the network works.
    case peer
    /// The user opened a tab or a pane of the computer that was on screen already.
    case opened
}

/// One control connection (`GET /api/control`, subprotocol `rex.control.v1`) to a Rex server.
/// Every method call and event goes through here. See the server's /llms.txt.
@MainActor
public final class RexControl {
    public enum State: Equatable {
        case idle
        case connecting
        case connected
        case failed(ConnectionFailure)
    }

    /// The newest API revision this client speaks. The hello sends it with no `api_min_revision`,
    /// so a server on any revision from 0 up to this one connects, and a newer server translates
    /// down to it. Features newer than revision 13 ask `negotiatedRevision` (`RexAPI`).
    public nonisolated static let apiRevision = 69

    /// The server address as configured.
    public let address: String
    /// Whether `address` can be connected to at all; `connect()` fails when it can't.
    public var hasValidAddress: Bool { transport != nil }
    public let client: ClientInfo
    public private(set) var state: State = .idle {
        didSet {
            inputActivity.connection(state == .connected)
            // The launch's wish is for its first attempt.
            if state != .connecting, state != .connected { opensTab = false }
            if !publishesLater { onStateChange?(state) }
            if state == .connected, oldValue != .connected { notifyConnected() }
        }
    }
    public private(set) var clientID: String?
    /// Counts the clients this connection has been on the server: it goes up at a welcome that
    /// says the client that was to be continued is gone (`ClientContinuity.ended`). What was
    /// opened under an earlier count (a pane's stream) left the server with that client.
    public private(set) var clientGeneration = 0
    /// The latest welcome went on with the client of the connection before.
    public private(set) var continuesClient = false
    /// The server refused a call that sets this client up (`session.bootstrap`), and may have carried out part of
    /// it: what the client has goes on, but no later connection goes on with it. The next hello names none.
    public var refusal: RexError?
    /// The sessions this client is attached to, and the streams that wait for one (`AttachWaits`).
    let attachWaits = AttachWaits()
    /// Something for the connection log that is not a change of state: the welcome's word on the
    /// client, a stream's refused handshake or ticket. The owner writes it (`ConnectionReporter.note`).
    public var onNote: ((ConnectionEvent) -> Void)?
    /// The largest message the server takes (`limits.max_message_bytes`, from the latest
    /// welcome; 64 KiB, the smallest a server may set, until one says). A request that is larger
    /// closes the connection with 1009, so `send` fails such a request alone, unsent, and
    /// `TerminalStream` cuts long input into writes under it (`WriteChunks`).
    public private(set) var maxMessageBytes = 65536
    /// The API revision this connection uses, from the latest welcome (`api_revision`; a server
    /// that leaves it out speaks revision 0). 0 before the first welcome.
    public private(set) var negotiatedRevision = 0
    /// The newest revision the server speaks (`api_server_revision`; left out means 0).
    public internal(set) var serverRevision = 0
    /// Optional behaviors the server lists in its welcome. Names this build doesn't know are
    /// kept and never looked at.
    public private(set) var features: Set<String> = []
    /// Retries have stopped because trying again can't help until something is changed
    /// (`ReconnectPolicy.FailureKind.final`): the server turned the client away, answered with a
    /// 4xx, shares no API revision with it, or TLS failed. Only the user asks again (`kick()`).
    public private(set) var retryStopped = false
    /// The server gave no answer time after time (`ReconnectPolicy.dormantAfter`): a computer that
    /// is off or out of reach. It is tried once per `ReconnectPolicy.dormantInterval`, in the
    /// foreground only, and when the user asks. The welcome ends it.
    public private(set) var dormant = false
    /// The app is in the background (`enteredBackground` until `wake`): no attempt is made, no
    /// ping is sent and nothing waits to be tried.
    public private(set) var suspended = false
    /// The tunnel breaker holds this host (`ReconnectGovernor`): several hosts stopped answering
    /// together, so one of them is tried and this one waits for its welcome.
    public private(set) var isHeld = false
    /// When the last welcome arrived.
    public private(set) var lastGood: Date?
    /// The app was in the background and this connection has not yet shown that it still works:
    /// set by `enteredBackground()`, ended by the pong to `wake()`'s ping or by a fresh welcome.
    public private(set) var awaitsVerdict = false
    /// No data path (a terminal stream, a RESUME included, a file's bytes, a port tunnel) may
    /// open a socket to this host now: the app is in the background, or it is back and the
    /// control connection has no verdict yet. A socket that looks up may have died while the app
    /// was suspended, and only the control connection asks a host that may be away.
    public var holdsData: Bool { suspended || awaitsVerdict }

    /// Which of this connection's terminal streams have typed input on its way.
    public let inputActivity = InputActivity()
    /// Testing: a simulated round-trip time for calls and terminal data sockets (`LinkDelay`).
    public var linkDelay = LinkDelay.none

    public var onEvent: ((_ seq: Int, _ event: JSONObject) -> Void)?
    public var onStateChange: ((State) -> Void)?

    private var task: (any ControlSocket)?
    /// Makes this connection's sockets, control and data; nil when the address is invalid.
    let transport: (any RexTransport)?
    /// Calls waiting for their answer, by request id.
    private var pending: [String: (Result<DecodedJSON, Error>) -> Void] = [:]
    /// When each of those calls was sent, by request id: the watchdog waits on the oldest. And
    /// whether it can answer at length (`BlockCall.answersAtLength`): a ping then waits longer.
    private var sentAt: [String: Sent] = [:]
    private struct Sent {
        var at: Date
        var long: Bool
        /// For the link's speed: when it left, whether its time is a program's, and whether it is a read of the gate.
        var left: Double
        var asksProgram: Bool
        var isGated: Bool
    }
    private var nextID = 0
    private var reconnectToken: String?
    private var welcomeWaiter: CheckedContinuation<Void, Error>?
    private var pingTimer: (any ControlTimer)?
    /// The system's time, or a test's (`ControlSeam.swift`).
    private let clock: any ControlClock
    /// Called when the next attempt is set for `delay` seconds from now: 0 at once, else the
    /// backoff's step. For the connection log; nothing else depends on it.
    public var onRetryScheduled: ((_ delay: Double) -> Void)?
    /// Called as an attempt begins, with what asked for it. For the connection log.
    public var onAttempt: ((AttemptTrigger) -> Void)?
    /// Called when retries stop because the server doesn't answer (`dormant`).
    public var onDormant: (() -> Void)?
    /// Called when the control socket is given up as dead, before anything is retried. For what
    /// else holds sockets to the same host.
    public var onSocketDead: (() -> Void)?
    private var generation = 0 {
        // The spare socket is the attempt's that dialled it.
        didSet { spare.drop() }
    }
    /// The data socket a launch opens ahead of its first pane.
    let spare: SpareSocket
    private var wantConnected = false
    /// Failures in a row with no answer from the server's side.
    private var silentRun = 0
    /// The last failure was an answer from the server's side, and the next try may work.
    private var answeredLast = false
    /// TLS failures in a row.
    private var tlsRun = 0
    /// What was left of a dormant host's wait when the app went to the background.
    private var dormantLeft: Double?
    /// When a dormant host's turn was due that a network change brought forward. Its next turn
    /// is an interval after that, not after the early attempt: bringing a turn forward moves it
    /// and adds none, so a path that keeps changing never gets a host asked more often.
    private var forwardedTurn: Date?
    /// The data sockets this connection opened (`openDataSocket`) and the tunnel sessions it
    /// made, for `hostDied()`. Weak: one that is gone is simply not found.
    private var dataSockets: [WeakSocket] = []
    private var tunnelSessions: [WeakSession] = []
    private struct WeakSocket {
        weak var socket: (any StreamSocket)?
    }
    private struct WeakSession {
        weak var session: TunnelSession?
    }
    /// How many data sockets `openDataSocket` has opened; tests count them.
    private(set) var dataSocketsOpened = 0
    /// Attempts made in this episode: since `connect()` or the last welcome.
    private var attempts = 0
    /// When the last attempt began, and the last one the user and the network asked for.
    private var lastAttempt: Date?
    private var lastUserAttempt: Date?
    private var lastNetworkAttempt: Date?
    /// When the last attempts of this episode began, whatever asked, the newest last: as many as `untilRoom` needs.
    private var began: [Date] = []
    /// Attempts of this episode that an opened tab brought (`.opened`). `attempts` and `lastAttempt` leave them out.
    private var openedAttempts = 0
    /// The attempt under way is one of those: it fails as if it had not been made, but for the breaker.
    private var isOpenedAttempt = false
    /// An opened tab waits for room. The schedule's own wait goes on beside it.
    private var openedWait: Task<Void, Never>?
    /// When the next attempt is due and what asks for it, kept while its wait is cancelled (the
    /// background, no network).
    private var nextAttemptAt: Date?
    private var nextTrigger = AttemptTrigger.backoff
    /// An attempt was let through and has not opened its socket yet.
    private var starting = false
    /// The attempt under way took a new socket for a change of route, and takes no other.
    private var moved = false
    /// An attempt is under way, or about to open its socket: what the governor counts.
    var isAttempting: Bool { state == .connecting || starting }
    /// What asked for the attempt that waits for room among the attempts under way
    /// (`ReconnectGovernor.Grant.queued`); `slotFreed()` asks again with it.
    private var queuedTrigger: AttemptTrigger?
    /// The deadline of the attempt under way, cancelled when the attempt ends.
    private var welcomeDeadline: Task<Void, Never>?
    /// `handleDrop` sets the state, then the facts that go with it, then tells the observer, so
    /// whoever hears of a failure reads `dormant`, `retryStopped` and `isHeld` as they are after it.
    private var publishesLater = false
    /// The phone has a network path, and whether it is cellular or a hotspot (`pathChanged`).
    private var pathSatisfied = true
    private var pathExpensive = false
    /// The attempt under way began with no network path and has seen none since: when the attempt
    /// before it started. Nil for any other attempt. `handleDrop` gives such an attempt back.
    private var beganWithoutPath: BeforeAttempt?
    /// Such an attempt was given back. The next one leaves the path that comes back time to
    /// settle (`RouteWatch`), so that the change of route usually finds no attempt to move. The
    /// time runs on through a path that comes and goes, so the attempt always comes.
    private var waitsForSettledPath = false
    private struct BeforeAttempt {
        var lastAttempt: Date?
    }
    /// The path the phone is on is cellular or a hotspot, as last told (`pathChanged`). For what costs money or data,
    /// and for the longer deadlines: how fast such a path answers now says nothing about a hole in it a moment later.
    /// What is only held back for the sake of speed asks `linkIsSlow`.
    public var onExpensivePath: Bool { pathExpensive }
    /// Every round trip shows on this link, by the ones measured on it (`LinkSpeed`); until one was, by its path:
    /// cellular and a hotspot count as slow. The one place that says so.
    public var linkIsSlow: Bool { link.isSlow ?? pathExpensive }
    /// The same by its round trips alone: false until one was measured, whatever the path. For what takes something
    /// away from a pane, which a fast cellular link must not see.
    public var linkIsMeasuredSlow: Bool { link.isSlow == true }
    /// The shortest round trip measured on the route the phone is on now.
    var shortestTrip: Duration? { link.shortestTrip.map { .seconds($0) } }
    /// Counts the path's reports after the first. Each may be another route, long before `RouteWatch` is sure of it.
    private(set) var pathReports = 0
    /// How many reads of a sync this connection takes at once (`CallGate.limit`). On a slow link it doubles each time
    /// as many came back together without waiting for each other, and halves when one did, so a thin one stays narrow
    /// and 3G is at its most after two round trips.
    public var callWidth: Int { linkIsSlow ? link.width : policy.syncCallsMost }
    /// `callWidth` is another one now.
    public var onCallWidth: ((Int) -> Void)?
    nonisolated static let protocolName = "rex.control.v1"
    private var link: LinkSpeed
    /// When the socket was made, and when it had taken the hello: it does once it is open, so its setup doesn't count.
    private var socketMade = 0.0
    private var helloTaken = Moment()
    /// The phone's path was reported at least once.
    private var pathIsKnown = false
    #if DEBUG
    /// Testing: how long every round trip is taken to be, however busy the machine is.
    public var tripForTesting: Double?
    /// The link's next trip, without a connection: it decides, as a new socket's first one does. `now`: when it left;
    /// one from before the phone's path was reported again is no shortest trip.
    public func measureForTesting(_ trip: Double, at now: Double = 0) {
        measure { $0.connects(at: now); $0.answered(sentAt: now, at: now + trip) }
    }
    #endif
    /// One fresh snapshot at a time for this host while the link is slow (`SnapshotTurns`).
    let snapshotTurns = SnapshotTurns()
    /// When anything last came in on the socket.
    private var lastInbound = Date.distantPast
    /// The ping that waits for its pong.
    private var pingOut: Int?
    private var pingSerial = 0
    private var watchdogArmed = false
    /// Who waits in `ping()` for the pong of the ping that is out.
    private var pongWaiters: [CheckedContinuation<Void, Error>] = []
    /// The pacing pings that wait for a pong (`paceProbe`), by their number.
    private var probes: [Int: CheckedContinuation<PaceSample, Never>] = [:]
    private var probeSerial = 0
    /// Counts the watchdog's waits, so one that was set before a drop, a stop or the background
    /// does nothing when it ends.
    private var watchdogSerial = 0
    /// The rules of reconnecting; this class keeps one host's state and asks.
    public let policy: ReconnectPolicy
    /// What this host shares with the others: the budget and the tunnel breaker.
    public let governor: ReconnectGovernor
    private(set) var governorID = 0
    private let random: () -> Double
    private var retryTask: Task<Void, Never>?
    private var connectedObservers: [@MainActor () -> Bool] = []
    private var routeObservers: [@MainActor () -> Bool] = []
    private var verdictObservers: [@MainActor () -> Bool] = []
    /// The terminal streams that run on this connection, by block. Weak: a stream that went
    /// without `stop()` is simply not found.
    private var streams: [String: WeakStream] = [:]
    private struct WeakStream {
        weak var stream: TerminalStream?
    }

    /// `address` is the server's HTTPS address, e.g. `https://mac.tailnet.ts.net`.
    /// `governor`: what the app's servers share when they reconnect; nil gives this connection
    /// one of its own (a connection made for one short job).
    public convenience init(address: String, client: ClientInfo, governor: ReconnectGovernor? = nil) {
        self.init(address: address, client: client, clock: SystemControlClock(),
                  transport: URLSessionTransport(address: address), governor: governor)
    }

    /// A connection whose sockets `transport` makes (RexSSH's `SSHTransport`). `address` only names
    /// the computer here: nothing is dialled from it.
    public convenience init(address: String, client: ClientInfo, transport: any RexTransport,
                            governor: ReconnectGovernor? = nil) {
        self.init(address: address, client: client, clock: SystemControlClock(), transport: transport, governor: governor)
    }

    /// `transport` makes the sockets: the sample computer's own, or a test's. `clock` replaces the
    /// system's time, for tests. `random`: a number from 0 to 1 for each wait's jitter.
    init(address: String, client: ClientInfo, clock: any ControlClock, transport: (any RexTransport)?,
         governor: ReconnectGovernor? = nil, random: @escaping () -> Double = { Double.random(in: 0..<1) }) {
        let governor = governor ?? ReconnectGovernor()
        self.governor = governor
        self.policy = governor.policy
        link = LinkSpeed(least: policy.syncCalls, most: policy.syncCallsMost)
        self.random = random
        self.address = address
        self.client = client
        self.clock = clock
        self.transport = transport
        spare = SpareSocket(clock: clock)
        governorID = governor.register(self)
    }

    /// The WebSocket origin (`wss://host[:port]`) for a server address, or nil if the address has
    /// no host or isn't http(s) or ws(s).
    public nonisolated static func webSocketBase(for address: String) -> URL? {
        guard var c = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = c.host, !host.isEmpty else { return nil }
        switch c.scheme?.lowercased() {
        case "https", "wss": c.scheme = "wss"
        case "http", "ws": c.scheme = "ws"
        default: return nil
        }
        c.path = ""
        c.query = nil
        c.fragment = nil
        return c.url
    }

    // MARK: Connection

    /// For one short job: the first attempt is the only one. When it fails, or the connection drops later,
    /// nothing tries again, and no change of network moves it.
    public var triesOnce = false

    /// At a launch: a tab of this computer opens with this connection, so its data socket may open ahead of it
    /// (`SpareSocket`). False again as its first attempt fails, and as the launch shows a tab of another computer
    /// (`AppModel.launchLeads`), which closes one that is held.
    public var opensTab: Bool {
        get { spare.isWanted }
        set { spare.isWanted = newValue }
    }

    /// Connects, and keeps the connection while it's wanted: after any failure, the first one
    /// included, it tries again as `ReconnectPolicy` and the `ReconnectGovernor` allow, until
    /// `disconnect()`. Throws if this first attempt fails; `state` reports the later ones.
    public func connect() async throws {
        try dial()
        try await welcome()
    }

    /// `connect()` for whoever goes by `state` alone: its socket is open and the hello sent when this returns,
    /// unless nothing may be dialled now.
    public func startConnecting() { try? dial() }

    private func dial() throws {
        guard transport != nil else {
            let f = ConnectionFailure.invalidAddress(address)
            state = .failed(f)
            throw f
        }
        wantConnected = true
        suspended = false
        // The first attempt is outside the budget, but not outside the breaker: while the tunnel
        // looks down, a host that is new waits for its turn like the others.
        if governor.request(governorID, exempt: true, now: clock.now.timeIntervalSinceReferenceDate) != .go {
            isHeld = true
            nextAttemptAt = clock.now
            nextTrigger = .first
            let f = ConnectionFailure.timedOut()
            state = .failed(f)
            throw f
        }
        try openSocket(.first)
    }

    public func disconnect() {
        wantConnected = false
        cancelRetry()
        endEpisode()
        retryStopped = false
        nextAttemptAt = nil
        awaitsVerdict = false
        queuedTrigger = nil
        welcomeDeadline?.cancel()
        welcomeDeadline = nil
        governor.remove(governorID)
        generation += 1
        pingTimer?.cancel()
        pingOut = nil
        endKept()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        attachWaits.cancelAll()
        failAll(RexError.local("disconnected"))
        resumeWelcome(throwing: RexError.local("disconnected"))
        state = .idle
    }

    /// Ends a client whose set-up was refused (`refusal`), with a normal close. The next one is made as after any
    /// drop, with the policy's waits; `final`: only when the person asks.
    public func startOver(final: Bool = false) {
        guard state == .connected, let refusal else { return }
        let normal = URLSessionWebSocketTask.CloseCode.normalClosure
        let closing = task
        task = nil
        closing?.cancel(with: normal, reason: nil)
        handleDrop(gen: generation, failure: ConnectionFailure(refusal, closeCode: normal.rawValue), final: final)
    }

    /// Disconnects for good and releases what the sockets ran on (`RexTransport.finish`). For a
    /// connection made for one short job; the control must not be used again.
    public func invalidate() {
        let closing = task
        disconnect()
        transport?.finish(closing: closing)
    }

    /// Opens a socket and sends the hello, in this turn. Every failure goes through `handleDrop`, which
    /// records it and plans the next attempt; the throw only tells the caller.
    private func openSocket(_ trigger: AttemptTrigger) throws {
        guard let transport else { throw ConnectionFailure.invalidAddress(address) }
        // The state is checked here, where the socket is opened, whatever its caller checked.
        // Not after `disconnect()`: an attempt that was let through a moment before it (a tap,
        // a wait that just ended) opens nothing. And only `connect()` starts over what is
        // there: any other attempt that finds a socket under way, or the connection up, opens
        // nothing and leaves that socket alone.
        guard wantConnected, trigger == .first || (state != .connected && task == nil) else {
            starting = false
            throw RexError.local(wantConnected ? "not needed" : "disconnected")
        }
        // Nothing is dialled that only the person can mend. It is no attempt: nothing counts it.
        if let why = transport.standstill {
            starting = false
            let f = ConnectionFailure(why)
            handleDrop(gen: generation, failure: f, dialled: false)
            throw f
        }
        retryStopped = false
        starting = false
        moved = false
        dormantLeft = nil
        beganWithoutPath = pathSatisfied ? nil : BeforeAttempt(lastAttempt: lastAttempt)
        waitsForSettledPath = false
        endOpenedWait()
        isOpenedAttempt = trigger == .opened
        began = Array((began + [clock.now]).suffix(policy.budgetAttempts))
        if !isOpenedAttempt { lastAttempt = clock.now }
        if trigger == .user { lastUserAttempt = clock.now }
        if trigger == .network {
            lastNetworkAttempt = clock.now
            if dormant, let due = nextAttemptAt, due > clock.now { forwardedTurn = due }
        }
        if isOpenedAttempt {
            openedAttempts += 1
            // The schedule's wait goes on after it (`nextAttemptAt`).
            cancelRetry()
        } else {
            attempts += 1
            nextAttemptAt = nil
        }
        queuedTrigger = nil
        onAttempt?(trigger)
        // An attempt still waiting for its welcome is superseded by this one.
        resumeWelcome(throwing: RexError.local("superseded"))
        task?.cancel()
        generation += 1
        let gen = generation
        state = .connecting
        #if DEBUG
        if unreachableForTesting != nil {
            let f = ConnectionFailure(URLError(.cannotConnectToHost))
            handleDrop(gen: gen, failure: f)
            throw f
        }
        #endif
        // Whoever heard of the attempt may have ended it.
        guard gen == generation else { throw RexError.local("superseded") }
        startSocket(transport, gen: gen)
    }

    /// Waits for the welcome of the attempt this turn began.
    private func welcome() async throws {
        try await withCheckedThrowingContinuation { welcomeWaiter = $0 }
    }

    /// Makes the socket of generation `gen`, sends the hello on it and sets the deadline for its
    /// welcome. The keepalive starts with the welcome (`handle`).
    private func startSocket(_ transport: any RexTransport, gen: Int) {
        let t = transport.controlSocket()
        t.maximumMessageSize = 8 * 1024 * 1024
        task = t
        t.resume()
        receiveLoop(t, gen: gen)
        if refusal != nil {
            refusal = nil
            reconnectToken = nil
            clientGeneration += 1
        }
        let helloText = JSONCodec.encode(Self.hello(client: client, reconnectToken: reconnectToken))
        let taken = Moment(), clock = clock
        helloTaken = taken
        socketMade = clock.uptime
        measure { $0.connects(at: socketMade) }
        t.send(.string(helloText)) { err in
            guard let err else {
                taken.came(at: clock.uptime)
                Task { @MainActor in self.openSpareSocket(gen: gen) }
                return
            }
            Task { @MainActor in self.handleDrop(gen: gen, failure: self.failure(err, t)) }
        }
        // Welcome timeout. Cancelled when the attempt ends, so it never sleeps on after it. A
        // computer that sends no byte gets the plain deadline. A launch dials before the phone's path is
        // reported: cellular gets its longer one all the same.
        let deadline = ProgressWait(seconds: { self.policy.connectDeadline(expensive: self.pathExpensive) },
                                    cap: policy.connectDeadlineHeard) { [weak transport] in transport?.heard ?? 0 }
        welcomeDeadline?.cancel()
        welcomeDeadline = Task { @MainActor in
            await deadline.run { await self.clock.sleep(seconds: $0) }
            guard !Task.isCancelled else { return }
            if self.state == .connecting, gen == self.generation { self.handleDrop(gen: gen, failure: .timedOut()) }
        }
    }

    /// Whether attempt `gen` still waits for its welcome, with the app in front.
    func isUnderWay(_ gen: Int) -> Bool { gen == generation && state == .connecting && wantConnected && !suspended }

    /// The route changed under an attempt (`pathChanged` with `interfaceChanged`): its socket
    /// may be on a route that is gone. The attempt takes a new socket, in this turn, and stays
    /// the same attempt: what waits for its welcome goes on waiting, the old socket's callbacks
    /// are dropped by their generation, and the new socket has its own full deadline. It is not
    /// counted as another attempt of the episode and asks the budget for nothing, but the floor
    /// runs from its start, and it is reported as an attempt. `ReconnectPolicy.kick` allows one
    /// per attempt.
    private func moveAttempt(_ trigger: AttemptTrigger) {
        guard let transport, wantConnected, state == .connecting, let old = task else { return }
        moved = true
        if !isOpenedAttempt { lastAttempt = clock.now }
        if !began.isEmpty { began[began.count - 1] = clock.now }
        onAttempt?(trigger)
        old.cancel()
        generation += 1
        let gen = generation
        // Said again, so the connection log gets this socket as its own line.
        state = .connecting
        // Whoever heard of it may have ended the attempt.
        guard gen == generation else { return }
        startSocket(transport, gen: gen)
    }

    /// The hello: the newest revision this client speaks and no minimum, so the server picks the
    /// newest one both sides have.
    nonisolated static func hello(client: ClientInfo, reconnectToken: String?) -> JSONObject {
        var hello: JSONObject = [
            "type": "hello",
            "api_revision": apiRevision,
            "client": [
                "kind": client.kind,
                "platform": client.platform,
                "name": client.name,
                "version": client.version,
                "label": client.label,
            ] as JSONObject,
        ]
        if let reconnectToken { hello["reconnect_token"] = reconnectToken }
        return hello
    }

    private func resumeWelcome(throwing error: Error) {
        guard let w = welcomeWaiter else { return }
        welcomeWaiter = nil
        w.resume(throwing: error)
    }

    /// The failure plus what the socket task knows: the upgrade's HTTP status, the close code and
    /// the reason sent with it.
    private func failure(_ error: Error, _ t: (any ControlSocket)?) -> ConnectionFailure {
        let status = (t?.response as? HTTPURLResponse)?.statusCode
        let close = t.flatMap { $0.closeCode == .invalid ? nil : $0.closeCode.rawValue }
        let reason = close == nil ? nil : t?.closeReason.flatMap { String(data: $0, encoding: .utf8) }
        return ConnectionFailure(error, httpStatus: status == 101 ? nil : status, closeCode: close,
                                 closeReason: reason?.isEmpty == true ? nil : reason)
    }

    // MARK: Liveness

    /// The keepalive: every `idlePing` seconds, a ping if nothing came in for that long. A ping
    /// that fails or gets no pong by its deadline drops the connection.
    private func startPings(gen: Int) {
        pingTimer?.cancel()
        pingTimer = clock.every(policy.idlePing) { [weak self] in
            guard let self, gen == self.generation, self.task != nil else { return }
            guard self.clock.now.timeIntervalSince(self.lastInbound) >= self.policy.idlePing else { return }
            self.ping(deadline: self.policy.pongDeadline(expensive: self.pathExpensive))
        }
    }

    /// Sends a ping and takes the connection for dead when it fails, or when no pong came and the
    /// computer was silent for `deadline` on every socket, up to a limit in all (`PongWait`). One
    /// ping waits at a time; `atReturn`, the return to the foreground with its shorter deadline,
    /// takes the place of one that waits.
    private func ping(deadline: Double, atReturn: Bool = false, onPong: (@MainActor () -> Void)? = nil) {
        guard let t = task, state == .connected, atReturn || pingOut == nil else { return }
        guard !suspended || policy.worksInBackground else { return }
        let gen = generation
        // The welcome came over it, so a shared connection has counted something by now.
        let shared = transport?.heard ?? 0 > 0
        let heard = arrived(shared: shared)
        pingSerial += 1
        let id = pingSerial, asked = clock.uptime, clock = clock
        pingOut = id
        t.sendPing { [weak self] err in
            let came = clock.uptime
            Task { @MainActor in
                guard let self, self.pingOut == id else { return }
                self.pingOut = nil
                if let err {
                    self.handleDrop(gen: gen, failure: self.failure(err, t))
                } else {
                    self.lastInbound = self.clock.now
                    onPong?()
                    self.endPongWaits()
                    self.tookTrip(from: asked, to: came, mayBeLong: atReturn)
                }
            }
        }
        Task { @MainActor [weak self, policy] in
            var heard = heard, toldStreams = false
            var wait = PongWait(shared ? .shared : atReturn ? .atReturn : .ordinary, deadline: deadline, policy: policy)
            while let step = wait.next(longCall: self?.sentAt.values.contains { $0.long } ?? false) {
                if wait.isLate, !toldStreams {
                    toldStreams = true
                    self?.controlLate()
                }
                await clock.sleep(seconds: step)
                guard let self, self.pingOut == id else { return }
                let now = self.arrived(shared: shared)
                // The attempt after a verdict that came later still goes at once.
                if wait.looked(after: step, heard: now != heard, pong: now.pongs != heard.pongs), wait.kind == .atReturn {
                    self.retryAtOnceUntil = clock.now.addingTimeInterval(deadline + 0.5)
                }
                heard = now
            }
            guard let self else { return }
            self.pingOut = nil
            self.handleDrop(gen: gen, failure: .timedOut(), keeps: !shared)
        }
    }

    /// One ping that only measures the route the phone is on now: the connection ends no sooner for want of its pong.
    /// As the app comes back the radio may still be waking: then it proves no slow link.
    private func measureRoute() {
        guard let t = task, state == .connected, !suspended || policy.worksInBackground else { return }
        let gen = generation, asked = clock.uptime, waking = awaitsVerdict, clock = clock
        t.sendPing { [weak self] err in
            let came = clock.uptime
            guard err == nil else { return }
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                self.lastInbound = clock.now
                self.tookTrip(from: asked, to: came, mayBeLong: waking)
            }
        }
    }

    /// A question that left at `sent` was answered at `came`. What came while a long answer was out may have waited
    /// behind it.
    private func tookTrip(from sent: Double, to came: Double, bytes: Int = 0, mayBeLong: Bool, read: String? = nil) {
        #if DEBUG
        let came = tripForTesting.map { sent + $0 } ?? came
        #endif
        let behind = sentAt.values.contains { $0.long }
        measure { $0.answered(sentAt: sent, at: came, bytes: bytes, mayBeLong: mayBeLong || behind, read: read) }
    }

    /// The one way the link's measure changes, so that what goes by it follows in the same turn: nobody waits a turn
    /// on a link that is fast now, and the gate takes its width.
    private func measure(_ change: (inout LinkSpeed) -> Void) {
        let wasSlow = linkIsSlow, width = callWidth
        change(&link)
        if wasSlow, !linkIsSlow { snapshotTurns.openUp() }
        if callWidth != width { onCallWidth?(callWidth) }
    }

    /// A ping has no pong by its deadline and waits on. One busy socket may be all that keeps it
    /// waiting, so every pane is asked to check its own.
    private func controlLate() {
        for s in streams.values { s.stream?.controlLate() }
    }

    /// What came from the computer so far, to compare with later. Over a shared connection every
    /// byte counts. Else the messages and pongs of all its sockets do. `lastInbound` stays the
    /// control socket's own, so the keepalive and the watchdog ask as often whatever the panes do.
    private func arrived(shared: Bool) -> Arrived {
        shared ? Arrived(count: transport?.heard ?? 0)
            : Arrived(count: transport?.heardElsewhere ?? 0, pongs: transport?.pongsElsewhere ?? 0, control: lastInbound)
    }

    private struct Arrived: Equatable {
        var count: UInt64
        var pongs: UInt64 = 0
        var control = Date.distantPast
    }

    /// The connection's one liveness watchdog. While a call waits for its answer (typed input
    /// is one: `terminal.write`), nothing at all coming in for `activityTimeout` sends a ping at
    /// once instead of at the keepalive's turn, so a host that is gone is found in seconds. It
    /// is no deadline on a call: frames that keep arriving keep it quiet however long one call
    /// takes, and a ping that is answered ends it until the next request.
    ///
    /// The silence counts from the later of the last frame in and the oldest call still
    /// waiting, and the one wait is set for exactly what is left of it, however many requests
    /// there are. Nothing waits in the background: `enteredBackground()` ends the wait, and the
    /// pong of the return starts a new one (`wake()`).
    private func armWatchdog() {
        guard !watchdogArmed, state == .connected, !pending.isEmpty else { return }
        guard !suspended || policy.worksInBackground else { return }
        watchdogArmed = true
        watchdogSerial += 1
        let serial = watchdogSerial
        let left = max(0, policy.activityTimeout(expensive: pathExpensive) - quiet)
        Task { @MainActor [weak self, clock] in
            await clock.sleep(seconds: left)
            guard let self, serial == self.watchdogSerial else { return }
            self.watchdogArmed = false
            guard self.state == .connected, !self.pending.isEmpty else { return }
            if self.quiet >= self.policy.activityTimeout(expensive: self.pathExpensive) {
                self.ping(deadline: self.policy.pongDeadline(expensive: self.pathExpensive))
            } else {
                self.armWatchdog()
            }
        }
    }

    /// How long nothing has come in while a call waited: since the last frame, or since the
    /// oldest waiting call went out if that was later.
    private var quiet: Double {
        let since = max(lastInbound, sentAt.values.lazy.map(\.at).min() ?? clock.now)
        return clock.now.timeIntervalSince(since)
    }

    /// Ends the watchdog's wait, if one is set: the wait that is sleeping does nothing.
    private func disarmWatchdog() {
        watchdogArmed = false
        watchdogSerial += 1
    }

    /// Asks the connection whether it is alive, now: a ping with the pong deadline, unless one
    /// waits already. For a data socket that got no answer to its handshake while this
    /// connection looked up (`TerminalStream`), and for a return to the front that reads nothing
    /// again: no pong drops the host as any missed pong does.
    public func checkLiveness() {
        ping(deadline: policy.pongDeadline(expensive: pathExpensive))
    }

    /// How long a data socket to this host may wait for the answer to its handshake: the
    /// connect deadline of the path the phone is on, also when that is reported during the wait, and
    /// longer while bytes come on a connection it shares with other sockets.
    var dataHandshakeWait: ProgressWait {
        ProgressWait(seconds: { [weak self, policy] in policy.connectDeadline(expensive: self?.pathExpensive ?? false) },
                     cap: policy.pongDeadlineHeard) { [weak transport] in transport?.heard ?? 0 }
    }

    private func receiveLoop(_ t: any ControlSocket, gen: Int) {
        t.receive { [weak self, clock] result in
            let came = clock.uptime
            var size = 0
            // Decode here, on URLSession's queue: a screen-read reply is up to ~1 MB and takes
            // milliseconds to parse. Order is kept because the next receive starts only after this
            // message is handled on the main actor.
            let parsed = result.map { msg -> DecodedJSON? in
                switch msg {
                case .string(let s):
                    size = s.utf8.count
                    return JSONCodec.decode(s).map(DecodedJSON.init)
                case .data(let d):
                    size = d.count
                    return JSONCodec.decode(d).map(DecodedJSON.init)
                @unknown default: return nil
                }
            }
            Task { @MainActor [size] in
                guard let self, gen == self.generation else { return }
                switch parsed {
                case .success(let m):
                    self.lastInbound = self.clock.now
                    if let m = m?.value as? JSONObject { self.handle(m, cameAt: came, size: size) }
                    self.receiveLoop(t, gen: gen)
                case .failure(let err):
                    self.handleDrop(gen: gen, failure: self.failure(err, t))
                }
            }
        }
    }

    // MARK: Retrying

    /// The control socket that got no answer, and the end of its time.
    private var kept: (socket: any ControlSocket, end: Task<Void, Never>)?
    /// As long as Rex keeps a client that lost its connection.
    private static let keepsFor: TimeInterval = 60

    /// Leaves a silent socket open, for nothing but its silence. URLSession's `cancel()` sends a close frame,
    /// and where only the way was gone for a while, that arrives with all the rest: the server then ends the
    /// client and all its streams, which the next hello would have continued. Nobody hears of what still
    /// comes on it (`generation`). It ends with the next welcome, `disconnect()`, the background, once nothing
    /// is tried any more, or after `keepsFor`.
    private func keep(_ socket: any ControlSocket) {
        endKept()
        kept = (socket, Task { [weak self, clock] in
            await clock.sleep(seconds: Self.keepsFor)
            if !Task.isCancelled { self?.endKept() }
        })
    }

    private func endKept() {
        kept?.end.cancel()
        kept?.socket.cancel()
        kept = nil
    }

    /// The one place a failed or dropped socket is handled: once per generation, so a socket that
    /// fails several ways at once counts once and backs off once. `dialled` false: the attempt was
    /// not made (`RexTransport.standstill`), so it says nothing about the host or the tunnel. `keeps`: the socket
    /// said nothing, and is not cancelled yet (`keep`).
    private func handleDrop(gen: Int, failure: ConnectionFailure, dialled: Bool = true, final: Bool = false, keeps: Bool = false) {
        guard gen == generation else { return }
        generation += 1
        pingTimer?.cancel()
        pingOut = nil
        let wasConnected = state == .connected, wasOpened = isOpenedAttempt
        isOpenedAttempt = false
        welcomeDeadline?.cancel()
        welcomeDeadline = nil
        if keeps, wantConnected, reconnectToken != nil, !triesOnce, refusal == nil, let task { keep(task) } else { task?.cancel() }
        task = nil
        attachWaits.cancelAll()
        failAll(RexError.local("connection lost"))
        resumeWelcome(throwing: failure)
        // The state first, since the facts below and the governor read it; its observer is
        // told after them (`publishesLater`).
        publishesLater = true
        state = .failed(failure)
        publishesLater = false
        // While the phone has no network a failure says nothing about the host: it counts
        // toward nothing, and nothing is tried until a path is back.
        let kind = policy.kind(of: failure, tlsInARow: wasOpened ? 0 : tlsRun, tunnelWorks: governor.tunnelWorks(besides: governorID))
        if !wasOpened { tlsRun = policy.isTLS(failure) ? tlsRun + 1 : 0 }
        // The first attempt of an episode, refused by the phone itself with no network from its
        // start to its end (a launch in Airplane Mode), sent nothing to anyone: the episode begins
        // with the next one, as at a launch with a network. An attempt that may have left the phone
        // counts, and so does every later one: a host that is backing off or dormant keeps its
        // schedule. This can't repeat by itself: with no path only `connect()` and a tap try.
        if let before = beganWithoutPath, attempts == 1, !pathSatisfied,
           ConnectionEvent.Cause.of(failure).cause == .noInternet {
            attempts = 0
            began = []
            lastAttempt = before.lastAttempt
            waitsForSettledPath = true
        }
        beganWithoutPath = nil
        // No answer at all: whatever else is open to this host is as dead as this socket.
        if kind == .silent { hostDied() }
        let silent = pathSatisfied && kind == .silent
        if pathSatisfied {
            silentRun = silent ? silentRun + (wasOpened ? 0 : 1) : 0
            answeredLast = kind == .answered
        }
        var wentDormant = false
        if wantConnected, kind != .final, !dormant, silentRun >= policy.dormantAfter {
            dormant = true
            wentDormant = true
        }
        // What the failure says about the tunnel, for the breaker: nothing came back (and
        // whether that is news), the server's side answered, or nothing can be told.
        // A TLS failure is an answer too: bytes came back from the host.
        let outcome: ReconnectGovernor.Outcome = silent
            ? .silent(evidence: policy.isTunnelEvidence(attempts: attempts + openedAttempts, dormant: dormant))
            : dialled && pathSatisfied && (failure.peerAnswered || policy.isTLS(failure)) ? .answered : .unknown
        // Trying again would be turned away the same way. Only that stops; an ordinary close,
        // 1008 `event backlog exceeded` included, is tried again.
        if wantConnected, kind == .final || final || !dialled || triesOnce { retryStopped = true }
        governor.failed(governorID, outcome, now: clock.now.timeIntervalSinceReferenceDate)
        // The breaker holds only what waits to be tried: a host whose retries stopped has no turn
        // to wait for, and must not be given one.
        if retryStopped {
            isHeld = false
        } else if wantConnected, governor.holds(governorID) {
            isHeld = true
        }
        // Every fact is as it is after this failure: now the observers hear of it.
        onStateChange?(state)
        if wentDormant { onDormant?() }
        onSocketDead?()
        guard wantConnected else { return }
        if retryStopped {
            endKept()
            cancelRetry()
            governor.stopped(governorID)
            return
        }
        if policy.retriesAtOnceAfterWake, wasConnected, clock.now < retryAtOnceUntil, mayRetry {
            retryAtOnceUntil = .distantPast
            plan(after: 0, .foreground)
            return
        }
        if wasOpened { rearm() } else { planNext() }
    }

    /// Whether anything may be tried on a timer now.
    private var mayRetry: Bool {
        wantConnected && state != .connected && !retryStopped && !isHeld && pathSatisfied
            && (!suspended || policy.worksInBackground)
    }

    /// Sets the wait for the next attempt of the schedule: the wait before the attempt that
    /// comes next in this episode, or a dormant host's interval. A host the breaker holds arms no
    /// wait, but its time goes on: when its turn comes, what is left of the wait is all it waits.
    private func planNext() {
        guard wantConnected, state != .connected, !retryStopped else { cancelRetry(); return }
        var delay = dormant ? policy.dormantInterval : policy.delay(step: attempts + 1, unit: random())
        if dormant, let due = forwardedTurn {
            delay = max(delay, due.addingTimeInterval(policy.dormantInterval).timeIntervalSince(clock.now))
        }
        forwardedTurn = nil
        // The settled change of route asks first (`kick(.network)`); this is for a path that came
        // back as it was, which is no change.
        if waitsForSettledPath { delay += policy.routeSettle }
        guard mayRetry else {
            cancelRetry()
            if isHeld {
                nextAttemptAt = clock.now.addingTimeInterval(delay)
                nextTrigger = .backoff
            }
            return
        }
        plan(after: delay, .backoff)
    }

    private func plan(after delay: Double, _ trigger: AttemptTrigger) {
        retryTask?.cancel()
        nextAttemptAt = clock.now.addingTimeInterval(delay)
        nextTrigger = trigger
        onRetryScheduled?(delay)
        retryTask = Task { @MainActor [weak self, clock] in
            if delay > 0 { await clock.sleep(seconds: delay) }
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            self.scheduled(trigger)
        }
    }

    /// Stops the wait. What it waited for stays known (`nextAttemptAt`), for `rearm`.
    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    /// Starts the wait again after it was cancelled (the background, no network, the breaker, an opened tab's attempt):
    /// for the time that was left of it, or for the next step if none was set.
    private func rearm() {
        guard retryTask == nil, task == nil, !starting, mayRetry else { return }
        if let at = nextAttemptAt {
            plan(after: max(0, at.timeIntervalSince(clock.now)), nextTrigger)
        } else {
            planNext()
        }
    }

    /// A wait ended, or a trigger asked within the budget: the governor says whether the attempt
    /// goes now, later, or not while the breaker is open.
    private func scheduled(_ trigger: AttemptTrigger) {
        guard task == nil, !starting else { return }
        if trigger == .user {
            starting = true
            tapped()
            return
        }
        guard mayRetry else { return }
        // The floor, whatever asked: from the third attempt on, none starts within `floor` of
        // the start of the one before. A host the breaker let go keeps it too. What an opened tab
        // brought puts an attempt off only as far as this host's share of the budget asks.
        let since = lastAttempt.map { clock.now.timeIntervalSince($0) }
        let left = max(policy.untilFloor(attempts: attempts, sinceLastAttempt: since), openedAttempts > 0 ? untilRoom : 0)
        if left > 0 {
            plan(after: left, trigger)
            return
        }
        // Only the first attempt of an episode is outside the budget.
        let exempt = attempts == 0
        switch governor.request(governorID, exempt: exempt, now: clock.now.timeIntervalSinceReferenceDate) {
        case .go:
            starting = true
            attempt(trigger)
        case .wait(let seconds):
            plan(after: seconds, trigger)
        case .held:
            isHeld = true
        case .queued:
            queuedTrigger = trigger
        }
    }

    private var untilRoom: Double { policy.untilRoom(sinceAttempts: began.map { clock.now.timeIntervalSince($0) }) }

    /// An opened tab asks: now, or once there is room. The schedule's own wait is left as it is.
    private func askForOpened(after delay: Double = 0) {
        endOpenedWait()
        openedWait = Task { @MainActor [weak self, clock] in
            if delay > 0 { await clock.sleep(seconds: delay) }
            guard let self, !Task.isCancelled else { return }
            self.openedWait = nil
            self.goForOpened()
        }
    }

    private func goForOpened() {
        guard task == nil, !starting, mayRetry, !dormant, openedAttempts < policy.openedAttempts else { return }
        let left = untilRoom
        if left > 0 { return askForOpened(after: left) }
        switch governor.request(governorID, exempt: false, now: clock.now.timeIntervalSinceReferenceDate) {
        case .go:
            starting = true
            attempt(.opened)
        case .wait(let seconds):
            askForOpened(after: seconds)
        case .held:
            heldByBreaker()
        case .queued:
            queuedTrigger = queuedTrigger ?? .opened
        }
    }

    private func endOpenedWait() {
        openedWait?.cancel()
        openedWait = nil
    }

    /// An attempt on another host ended: this one, which waited for room, asks again. No timer
    /// ran meanwhile and nothing was logged.
    func slotFreed() {
        guard let trigger = queuedTrigger else { return }
        queuedTrigger = nil
        if trigger == .opened { return askForOpened() }
        Task { @MainActor in self.scheduled(trigger) }
    }

    /// The user's attempt: past the breaker, the budget, the floor and the path monitor, but not
    /// past the count of attempts under way. With that full it waits for room.
    private func tapped() {
        guard wantConnected, state != .connected, task == nil, !suspended || policy.worksInBackground else {
            starting = false
            return
        }
        switch governor.requestTap(governorID) {
        case .go:
            isHeld = false
            attempt(.user)
        case .queued:
            starting = false
            queuedTrigger = .user
        case .wait, .held:
            starting = false
        }
    }

    /// One attempt that is not `connect()`'s. Not private: a test runs it at the moment it wants.
    func attempt(_ trigger: AttemptTrigger) {
        // Nothing opens in the background, an attempt that was let through a moment ago included.
        guard !suspended || policy.worksInBackground else {
            starting = false
            governor.failed(governorID, .unknown, now: clock.now.timeIntervalSinceReferenceDate)
            return
        }
        starting = true
        // A failure is handled already: `handleDrop` recorded it and planned the next try, if any.
        try? openSocket(trigger)
    }

    /// The episode is over: the welcome arrived, or the connection is not wanted.
    private func endEpisode() {
        silentRun = 0
        answeredLast = false
        tlsRun = 0
        dormantLeft = nil
        attempts = 0
        began = []
        openedAttempts = 0
        isOpenedAttempt = false
        endOpenedWait()
        dormant = false
        isHeld = false
        starting = false
    }

    /// Try Again: the user saw why the connection stopped and wants another attempt, which `kick`
    /// makes. Moving to the computer isn't that: a refused sign-in isn't offered again for it.
    public func tryAgain() {
        transport?.personAsks()
        kick(.user)
    }

    /// Asks for one attempt: the user asked (the default), the network changed, the app came
    /// back, or the breaker let this host go. Does nothing while connected or not wanted.
    /// `ReconnectPolicy.kick` decides what the request gets. A user's request is always let
    /// through, at most once per `userSpacing` and with fewer than `maxInFlight` attempts under
    /// way, and does nothing while this host's attempt is under way; the others keep the floor
    /// and the budget, but for a tab the user opened, which passes the floor (`askForOpened`). No
    /// request cancels an attempt under way or opens a second socket beside it; a change of route alone moves it to a new socket, once (`moveAttempt`). The backoff
    /// never starts over here: only a welcome does that.
    public func kick(_ trigger: AttemptTrigger = .user) {
        guard wantConnected, state != .connected, !triesOnce else { return }
        let since = lastAttempt.map { clock.now.timeIntervalSince($0) }
        switch policy.kick(trigger, connecting: state == .connecting || starting, dormant: dormant,
                           stopped: retryStopped, held: isHeld, selected: governor.isSelected(governorID),
                           suspended: suspended, pathSatisfied: pathSatisfied, attempts: attempts,
                           sinceLastAttempt: since,
                           sinceLastUser: lastUserAttempt.map { clock.now.timeIntervalSince($0) },
                           sinceLastNetwork: lastNetworkAttempt.map { clock.now.timeIntervalSince($0) },
                           dormantLeft: dormantLeft, moved: moved, opened: openedAttempts) {
        case .ignore:
            rearm()
        case .move:
            moveAttempt(trigger)
        case .now:
            cancelRetry()
            isHeld = false
            starting = true
            Task { @MainActor in self.tapped() }
        case .budgeted where trigger == .opened:
            // One that waits already goes as soon as it may.
            if openedWait == nil { askForOpened() }
        case .budgeted:
            cancelRetry()
            Task { @MainActor in self.scheduled(trigger) }
        case .after(let left):
            // A wait that ends sooner is left to make the attempt.
            if retryTask != nil, let at = nextAttemptAt, at <= clock.now.addingTimeInterval(left) { return }
            plan(after: left, trigger)
        }
    }

    /// The app went to the background: nothing is tried or pinged there, no wait stays armed,
    /// and an attempt that is under way is given up. A connection that is up is left as it is,
    /// but from now until its verdict after the return no data path opens a socket to this host
    /// (`holdsData`). `wake()` ends it.
    public func enteredBackground() {
        suspended = true
        guard !policy.worksInBackground else { return }
        endKept()
        spare.drop()
        // Nothing waits in the background: a stream that waited for its session's attach is told.
        attachWaits.cancelAll()
        awaitsVerdict = true
        measure { $0.away(at: clock.uptime, costly: pathExpensive) }
        queuedTrigger = nil
        // A dormant host's wait counts time in the foreground: what is left of it is kept. An
        // attempt that is given up here was its turn all the same.
        if dormant, retryTask != nil || state == .connecting {
            dormantLeft = state == .connecting ? policy.dormantInterval
                : max(0, (nextAttemptAt ?? clock.now).timeIntervalSince(clock.now))
        }
        cancelRetry()
        endOpenedWait()
        pingTimer?.cancel()
        pingOut = nil
        endPongWaits(RexError.unsent("in the background"))
        endProbes()
        disarmWatchdog()
        // A data socket still in its handshake is given up, as the attempt below is.
        for s in streams.values { s.stream?.enteredBackground() }
        if state == .connecting { cancelAttempt() }
    }

    // MARK: What else is open to the host

    /// The control socket got no answer: every data socket and tunnel connection to this host
    /// is dropped at once, with no close frame, so nothing goes on sending to a computer that
    /// is away. A stream keeps its RESUME token and raises its fence as on any drop, and comes
    /// back with the control connection's welcome, with only the bytes it missed.
    private func hostDied() {
        // Each stream ends its own, as the handshake or the stream on it needs.
        let ended = streams.values.flatMap { $0.stream?.hostDied() ?? [] }, sockets = dataSockets.compactMap(\.socket)
        dataSockets = []
        for s in sockets where !ended.contains(where: { $0 === s }) { s.abort() }
        tunnelSessions.removeAll { $0.session == nil }
        for t in tunnelSessions { t.session?.abortAll() }
    }

    /// A data socket was opened to this host.
    func opened(_ socket: any StreamSocket) {
        dataSocketsOpened += 1
        dataSockets.removeAll { $0.socket == nil }
        dataSockets.append(WeakSocket(socket: socket))
    }

    /// The session that carries one browser's tunnel connections to this host. Every connection
    /// it opens asks this host's gate first (`TunnelSession.open`), and all of them are dropped
    /// when the control socket dies. Nil when the address is invalid, and on the sample computer.
    public func makeTunnelSession() -> TunnelSession? {
        let made = transport?.tunnelSession(handshakeDeadline: { [weak self] in
            self?.dataHandshakeWait.seconds() ?? ReconnectPolicy.standard.connectDeadline
        }, gate: { [weak self] in
            guard let self else { return false }
            return self.state == .connected && !self.holdsData
        })
        guard let session = made else { return nil }
        session.handshakeWait = { [weak self] in self?.dataHandshakeWait }
        tunnelSessions.removeAll { $0.session == nil }
        tunnelSessions.append(WeakSession(session: session))
        return session
    }

    /// Gives up the attempt under way, as a lost connection: it counts as an attempt made (the
    /// floor runs from its start) and as no failure of the host.
    private func cancelAttempt() {
        generation += 1
        welcomeDeadline?.cancel()
        welcomeDeadline = nil
        task?.cancel()
        task = nil
        let f = ConnectionFailure(URLError(.networkConnectionLost))
        resumeWelcome(throwing: f)
        state = .failed(f)
        governor.failed(governorID, .unknown, now: clock.now.timeIntervalSinceReferenceDate)
    }

    /// Calls `body` each time this connection, up since before the app left, has answered the
    /// ping of the return (`wake()`), until it returns false. A fresh welcome is the other
    /// verdict, and `observeConnected` reports that one.
    public func observeVerdict(_ body: @escaping @MainActor () -> Bool) {
        verdictObservers.append(body)
    }

    /// The connection that was up before the background answered: data paths may open again.
    private func verdict() {
        guard awaitsVerdict else { return }
        awaitsVerdict = false
        let current = verdictObservers
        verdictObservers = []
        let kept = current.filter { $0() }
        verdictObservers = kept + verdictObservers
    }

    /// The phone's network path was reported. No path: nothing is tried until one is back, and
    /// what fails meanwhile counts toward nothing. `interfaceChanged`: the route really changed
    /// (`RouteWatch`: another kind of interface, other tunnel addresses, or a path after none,
    /// once it has settled). Then a connection that is up is pinged and never torn down (a
    /// tailnet address stays the same across interfaces), and a host that is down gets one
    /// attempt if the floor allows. A report that is no such change asks for nothing: a wait
    /// that no path had stopped goes on where it was. A move between Wi-Fi and cellular alone is measured at once,
    /// by a ping that ends nothing (`measureRoute`).
    public func pathChanged(satisfied: Bool, expensive: Bool, interfaceChanged: Bool) {
        let was = pathSatisfied
        // The first report says where the phone has been all along, and no path is no other kind of path: what the
        // old one costs stays until the next is there.
        let first = !pathIsKnown, kindChanged = satisfied && expensive != pathExpensive
        // What was measured over the old route says nothing about the new one: another
        // interface, other tunnel addresses, a path after none, or a move between Wi-Fi and
        // cellular.
        let moved = interfaceChanged || kindChanged && !first
        pathIsKnown = true
        pathSatisfied = satisfied
        if !first { pathReports += 1 }
        measure {
            if satisfied { pathExpensive = expensive }
            if !first { $0.doubted(at: clock.uptime) }
            if moved { $0.rerouted(at: clock.uptime, costly: pathExpensive, kindChanged: kindChanged) }
        }
        if satisfied { beganWithoutPath = nil }
        if moved {
            spare.drop()
            notifyRoute()
        }
        guard wantConnected else { return }
        guard satisfied else { cancelRetry(); return }
        if state == .connected {
            // With a ping out the connection is being checked already, over the old route: the new one is measured.
            if interfaceChanged, pingOut == nil { checkLiveness() } else if moved { measureRoute() }
        } else if interfaceChanged {
            kick(.network)
        } else if !was {
            rearm()
        }
    }

    /// The breaker opened and this host is not the one that is tried.
    func heldByBreaker() {
        // Not a dormant host: it keeps its own timer, open breaker or not.
        guard wantConnected, state != .connected, !retryStopped, !dormant else { return }
        isHeld = true
        queuedTrigger = nil
        endOpenedWait()
        cancelRetry()
    }

    /// This host is now the one the breaker tries: its schedule goes on, with what is left of
    /// its wait.
    func becameTestHost() {
        guard isHeld else { return }
        isHeld = false
        rearm()
    }

    /// A host answered, so the tunnel works: this host goes after `delay` seconds, if its floor
    /// and the budget allow, else when they do.
    func releasedByBreaker(after delay: Double) {
        guard isHeld else { return }
        isHeld = false
        guard mayRetry else { return }
        plan(after: delay, .peer)
    }

    /// The last attempt failed and no connection is up: the state is `.failed`.
    public var failedNow: Bool {
        if case .failed = state { return true }
        return false
    }

    /// Whether this host is reached through the tailnet, and so has a part in the tunnel breaker.
    public var sharesTailnet: Bool { transport?.sharesTailnet ?? true }

    /// The app wants this host connected: `connect()` until `disconnect()`.
    var isWanted: Bool { wantConnected }

    /// How this host looks to `TunnelSuspicion`: up, silent, answering, or saying nothing either
    /// way. It is silent from its first failure with no answer until a welcome or an answer,
    /// through the attempts in between and while it is dormant. A TLS failure is an answer.
    public var tunnelFact: TunnelSuspicion.Host {
        if state == .connected { return .up }
        if retryStopped { return .unknown }
        if silentRun > 0 { return .unanswered }
        return answeredLast ? .answered : .unknown
    }

    /// Whether this host is down and would be tried: what the governor orders and counts.
    var wantsAttempts: Bool { wantConnected && state != .connected && !retryStopped }

    /// How long `wake()` waits for a pong on Wi-Fi before it takes the connection for dead.
    public static let wakeTimeout: Double = ReconnectPolicy.standard.wakePongDeadline
    /// A drop before this time is retried at once, once: the app just came back (`wake()`).
    private var retryAtOnceUntil = Date.distantPast

    /// Back in the foreground. A connection that looks up may have died while the app was
    /// suspended, and calls on it would hang until they time out. So it is pinged: no pong within
    /// the wake deadline (longer while its bytes come, `PongWait`), or a failed ping, counts as a
    /// drop, and the next attempt starts at once instead of after the backoff. Not connected: `kick(.foreground)`, which the floor and the
    /// budget hold, and which leaves a dormant host alone unless it is the selected one.
    public func wake() {
        #if DEBUG
        if unreachableForTesting == false { unreachableForTesting = nil }
        #endif
        suspended = false
        guard wantConnected else { awaitsVerdict = false; return }
        guard state == .connected, task != nil else {
            // The selected host is the one the user came back for: if the breaker holds it, it
            // takes the turn, and the policy then says whether it is tried now.
            if isHeld { governor.giveTurnToSelected(governorID) }
            kick(.foreground)
            return
        }
        measure { $0.away(at: clock.uptime, costly: pathExpensive) }
        startPings(gen: generation)
        let deadline = policy.wakePongDeadline(expensive: pathExpensive)
        // The socket usually fails by itself moments after the app wakes; that drop retries at once too.
        retryAtOnceUntil = clock.now.addingTimeInterval(deadline + 0.5)
        ping(deadline: deadline, atReturn: true) { [weak self] in
            self?.retryAtOnceUntil = .distantPast
            self?.verdict()
            // Calls that were waiting before the background are watched again, from now.
            self?.armWatchdog()
        }
    }

    /// Returns when the connection answers a ping. Throws when it is not connected, when the
    /// app is in the background, or when the connection is lost first. The ping is the
    /// connection's own, with the pong deadline: no pong in time drops the host, as any missed
    /// pong does, and that ends this wait. With a ping out already, this waits for its pong.
    /// In the background the wait ends with nothing dropped, as every other wait does there.
    /// For a stream that asked the connection to check itself (`checkLiveness`); an upload
    /// paces itself with `paceProbe`, which drops nothing.
    func ping() async throws {
        guard task != nil, state == .connected else { throw RexError.unsent("not connected") }
        guard !suspended || policy.worksInBackground else { throw RexError.unsent("in the background") }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            pongWaiters.append(c)
            ping(deadline: policy.pongDeadline(expensive: pathExpensive))
        }
    }

    /// A ping for an upload to pace itself by (`UploadPacer`): a ping of its own, so its time is
    /// never an earlier ping's. It only measures. No pong within the pong deadline is a slow
    /// sample and nothing more: only the connection's own pings (`ping(deadline:)`) drop a
    /// host. The wait always ends: with the pong, at the deadline, with the connection, or
    /// when the app goes to the background.
    func paceProbe() async -> PaceSample {
        guard let t = task, state == .connected, !suspended || policy.worksInBackground else { return .none }
        probeSerial += 1
        let id = probeSerial
        let deadline = policy.pongDeadline(expensive: pathExpensive)
        return await withCheckedContinuation { (c: CheckedContinuation<PaceSample, Never>) in
            probes[id] = c
            t.sendPing { [weak self] err in
                Task { @MainActor in
                    guard let self, let c = self.probes.removeValue(forKey: id) else { return }
                    if err == nil { self.lastInbound = self.clock.now }
                    c.resume(returning: err == nil ? .answered : .none)
                }
            }
            Task { @MainActor [weak self, clock] in
                await clock.sleep(seconds: deadline)
                guard let self, let c = self.probes.removeValue(forKey: id) else { return }
                c.resume(returning: .slow)
            }
        }
    }

    /// Ends every pacing ping's wait with no sample.
    private func endProbes() {
        let waiting = probes
        probes = [:]
        for (_, c) in waiting { c.resume(returning: .none) }
    }

    /// Ends the wait of everyone in `ping()`: with the pong (nil), or with why none will come.
    private func endPongWaits(_ error: Error? = nil) {
        let waiting = pongWaiters
        pongWaiters = []
        for c in waiting {
            if let error { c.resume(throwing: error) } else { c.resume() }
        }
    }

    #if DEBUG
    /// Testing: attempts fail as an unreachable host's do until `wake()` (false), or always (true).
    private var unreachableForTesting: Bool?

    /// Testing (`-wakeTest`): loses the connection as iOS does a suspended app's sockets, and
    /// attempts fail until the app is back, as a suspended app makes none. With `unreachable`,
    /// they keep failing after it.
    public func dropForTesting(unreachable: Bool) {
        unreachableForTesting = unreachable
        guard task != nil else { return }
        handleDrop(gen: generation, failure: ConnectionFailure(URLError(.networkConnectionLost)))
    }

    /// Testing (`-dropTest`): the connection is dropped with the app in front, as a missed
    /// pong drops it: the control socket and every data socket go, and attempts fail for
    /// `seconds`. Then one attempt is asked for. The server ends the client at once, so the
    /// welcome that follows is a new client's.
    public func loseHostForTesting(for seconds: TimeInterval) {
        unreachableForTesting = true
        hostDied()
        if task != nil { handleDrop(gen: generation, failure: ConnectionFailure(URLError(.networkConnectionLost))) }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            guard let self else { return }
            self.unreachableForTesting = nil
            self.kick(.user)
        }
    }
    #endif

    /// Calls `body` each time the connection becomes connected, the first time and after every
    /// reconnect, until it returns false. This connection is the only thing that retries; what
    /// depends on it (a `TerminalStream`) waits here instead of polling or retrying on its own.
    /// `body` runs as soon as `state` is `.connected`, after `onStateChange`.
    public func observeConnected(_ body: @escaping @MainActor () -> Bool) {
        connectedObservers.append(body)
    }

    /// Calls `body` each time the route to the server changed under the connection, whether or
    /// not the connection survived it (`pathChanged`: a real change of route, or a move between
    /// a costly path and Wi-Fi), until it returns false. For what was measured over the route
    /// (`EchoGate`); nothing is asked of the connection here.
    public func observeRoute(_ body: @escaping @MainActor () -> Bool) {
        routeObservers.append(body)
    }

    private func notifyRoute() {
        let current = routeObservers
        routeObservers = []
        let kept = current.filter { $0() }
        routeObservers = kept + routeObservers
    }

    private func notifyConnected() {
        // An observer added from inside a call is kept for the next time.
        let current = connectedObservers
        connectedObservers = []
        let kept = current.filter { $0() }
        connectedObservers = kept + connectedObservers
    }

    private func failAll(_ err: Error) {
        let p = pending
        pending.removeAll()
        sentAt.removeAll()
        disarmWatchdog()
        endPongWaits(err)
        endProbes()
        for (_, c) in p { c(.failure(err)) }
    }

    private func handle(_ m: JSONObject, cameAt came: Double, size: Int) {
        guard let type = m.str("type") else { return }
        // Nothing counts before the welcome, and there is one.
        guard (state == .connected) != (type == "welcome") else { return }
        switch type {
        case "welcome":
            // Another protocol under this address, or none named: nothing of what it says is taken over.
            guard m.str("protocol") == Self.protocolName else {
                let code = URLSessionWebSocketTask.CloseCode.protocolError.rawValue
                return handleDrop(gen: generation, failure: ConnectionFailure(
                    domain: ConnectionFailure.rexDomain, code: code, message: "The server speaks \(m.str("protocol") ?? "no named protocol"), not \(Self.protocolName).", closeCode: code))
            }
            endKept()
            // Before the new token and ID are taken: was a client to be continued, and is it gone?
            let sentToken = reconnectToken != nil
            let client = m.obj("client")
            let resumed = client?["resumed"] as? Bool
            let id = client?.str("id").flatMap { $0.isEmpty ? nil : $0 }
            continuesClient = sentToken && resumed == true
            if ClientContinuity.ended(sentToken: sentToken, resumed: resumed, previousID: clientID, id: id) {
                clientGeneration += 1
                onNote?(.client(continued: false))
            } else if continuesClient {
                onNote?(.client(continued: true))
            }
            attachWaits.newConnection()
            clientID = id
            reconnectToken = client?.str("reconnect_token")
            if let lim = m.obj("limits"), let mx = lim.int("max_message_bytes") { maxMessageBytes = mx }
            // Every welcome, a resumed one included: the server may have been updated or
            // downgraded since the last. Set before `state`, whose observers read them.
            negotiatedRevision = m.int("api_revision") ?? 0
            serverRevision = m.int("api_server_revision") ?? 0
            features = Set((m["features"] as? [Any])?.compactMap { $0 as? String } ?? [])
            endEpisode()
            cancelRetry()
            welcomeDeadline?.cancel()
            welcomeDeadline = nil
            nextAttemptAt = nil
            // A fresh welcome is a verdict too: the host is there.
            awaitsVerdict = false
            lastGood = clock.now
            lastInbound = clock.now
            // The welcome may be heard before the socket says that it took the hello. Then the trip is known only with
            // the socket's setup.
            let taken = helloTaken.at.flatMap { $0 < came ? $0 : nil }
            tookTrip(from: taken ?? socketMade, to: came, mayBeLong: taken == nil)
            governor.welcomed(governorID)
            startPings(gen: generation)
            state = .connected
            welcomeWaiter?.resume()
            welcomeWaiter = nil
        case "response":
            guard let id = m.str("id"), let c = pending.removeValue(forKey: id) else { return }
            let e = m.obj("error")
            if let sent = sentAt.removeValue(forKey: id) {
                tookTrip(from: sent.left, to: came, bytes: size, mayBeLong: sent.asksProgram || e?.str("code") == "timeout",
                         read: sent.isGated ? id : nil)
            }
            if let e {
                c(.failure(RexError(code: e.str("code") ?? "internal", message: e.str("message") ?? "error", status: e.int("status") ?? 500)))
            } else {
                c(.success(DecodedJSON(m["payload"] ?? NSNull())))
            }
        case "event":
            let event = m.obj("payload") ?? [:]
            if event.str("type") == "session_destroyed", let id = event.obj("payload")?.str("session_id") { attachWaits.ended(id) }
            onEvent?(m.int("seq") ?? 0, event)
        default:
            break
        }
    }

    // MARK: Streams

    func streamStarted(_ stream: TerminalStream) {
        streams[stream.blockID] = WeakStream(stream: stream)
    }

    func streamStopped(_ stream: TerminalStream) {
        if streams[stream.blockID]?.stream === stream { streams[stream.blockID] = nil }
    }

    /// The data sockets that carry a stream now.
    var streamsLive: Int { streams.values.count { $0.stream?.isLive == true } }

    /// One more does, and the link is shared from now on: each looks at the time its socket has.
    func streamWentLive() { for s in streams.values { s.stream?.look() } }

    /// The running stream of a block, whose queue every input to that pane goes through. Nil
    /// when no pane of this connection shows the block.
    public func stream(block: String) -> TerminalStream? {
        streams[block]?.stream
    }

    /// Whether a pane on screen has yet to be given its first screen (`TerminalStream.owesFirstScreen`).
    /// Nil while no stream of one runs.
    public var firstScreenOwed: Bool? {
        let shown = streams.values.compactMap(\.stream).filter(\.isOnScreen)
        return shown.isEmpty ? nil : shown.contains(where: \.owesFirstScreen)
    }

    /// Whether that screen is on its way: the server has begun to send it.
    public var firstScreenArrives: Bool {
        streams.values.contains { $0.stream.map { $0.isOnScreen && $0.isLive && $0.owesFirstScreen } ?? false }
    }

    // MARK: Calls

    /// A request that has left, and its answer once that is in.
    @MainActor public final class SentCall {
        fileprivate let method: String
        fileprivate let payload: JSONObject?
        fileprivate let generation: Int
        /// See `AttachWaits.endings`.
        fileprivate let endings: [String: Int]
        private var reply: Result<DecodedJSON, Error>?
        private var waiter: CheckedContinuation<DecodedJSON, Error>?

        fileprivate init(_ method: String, _ payload: JSONObject?, on control: RexControl) {
            self.method = method
            self.payload = payload
            generation = control.generation
            endings = control.attachWaits.endings
        }

        fileprivate func answered(_ r: Result<DecodedJSON, Error>) {
            reply = r
            waiter?.resume(with: r)
            waiter = nil
        }

        fileprivate func answer() async throws -> DecodedJSON {
            if let reply { return try reply.get() }
            return try await withCheckedThrowingContinuation { waiter = $0 }
        }
    }

    /// Hands a request to the socket before this returns, so that nothing of a later turn leaves before it.
    /// Its answer, or why it never left, comes from `answer(to:)`, which is asked once.
    public func callNow(_ method: String, _ payload: JSONObject? = nil) -> SentCall {
        let call = SentCall(method, payload, on: self), isGated = CallGate.takesPlace()
        // `neverSent`: a caller that must not repeat a request (typed input) may send this one again.
        if let t = task, state == .connected {
            // A method newer than this connection's revision: the answer is known, so don't ask.
            if let e = Self.tooNew(method, for: negotiatedRevision) { call.answered(.failure(e)) } else {
                send(method, payload, isGated: isGated, on: t) { call.answered($0) }
            }
        } else {
            call.answered(.failure(RexError.unsent("not connected")))
        }
        return call
    }

    public func answer(to call: SentCall) async throws -> JSONObject {
        try await reply(to: call) as? JSONObject ?? [:]
    }

    private func reply(to call: SentCall) async throws -> Any {
        let reply = try await call.answer()
        // The server attached a session on this connection: a stream that waited for it goes on.
        let attached = AttachWaits.attaches(method: call.method, payload: call.payload, answer: reply.value as? JSONObject)
            .filter { call.endings[$0] == attachWaits.endings[$0] }
        if !attached.isEmpty, call.generation == generation { attachWaits.attach(attached) }
        let delay = linkDelay
        if !delay.isZero { try? await Task.sleep(for: delay.oneWay) }
        return reply.value
    }

    @discardableResult
    public func call(_ method: String, _ payload: JSONObject? = nil) async throws -> JSONObject {
        let any = try await callAny(method, payload)
        return any as? JSONObject ?? [:]
    }

    public func callAny(_ method: String, _ payload: JSONObject? = nil) async throws -> Any {
        let delay = linkDelay
        if !delay.isZero { try? await Task.sleep(for: delay.oneWay) }
        return try await reply(to: callNow(method, payload))
    }

    /// Whether a call that the server refuses until `session` is attached on this connection
    /// may leave now. Right after a reconnect the app attaches its
    /// sessions again, and a call that leaves in between is refused; one that left after
    /// `session.bootstrap` and before the attach is refused with a plain `bad_request`, which
    /// is not told apart from a real no. So the caller waits here for the attach's answer.
    ///
    /// True at once when the session is attached, when there is no connection (the call then
    /// fails unsent, and its caller waits for the connection as before), and when an earlier
    /// wait for the session ran to `cap`: an attach this connection's calls don't show must not
    /// hold a call back twice. False when the wait ended without the attach: it was cancelled
    /// (the connection dropped, the app went to the background) or `cap` passed. The caller
    /// asks again later.
    public func mayCall(attachedTo session: String, cap: Duration = TerminalStream.attachWaitCap,
                        sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }) async -> Bool {
        guard state == .connected, !attachWaits.mayCall(session) else { return true }
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            guard let id = attachWaits.wait(for: session, { c.resume(returning: $0) }) else {
                c.resume(returning: true)
                return
            }
            Task { @MainActor [attachWaits] in
                await sleep(cap)
                attachWaits.giveUp(id)
            }
        }
    }

    /// `callAny` would wait for or refuse before the send is left to it.
    func start(_ method: String, _ payload: JSONObject?, answer: @escaping @MainActor (Result<JSONObject, Error>) -> Void) -> Bool {
        guard linkDelay.isZero, let t = task, state == .connected, Self.tooNew(method, for: negotiatedRevision) == nil else { return false }
        // The answer goes to the caller in a turn of its own, as `callAny`'s does: nothing of
        // the caller's runs inside this connection's own handling of a reply or a loss.
        send(method, payload, on: t) { reply in
            Task { @MainActor in answer(reply.map { $0.value as? JSONObject ?? [:] }) }
        }
        return true
    }

    /// Sends every request in `calls` in this one turn of the main actor, in order, then waits
    /// for all the answers, which come back in the same order whatever order they arrive in.
    ///
    /// The socket keeps the order of sends, and the server runs its ordered methods (`move_block`,
    /// `block.close`, `new_window`, …) in arrival order on a connection. Separate calls, `async
    /// let` or a task group promise no order, so a sequence that depends on it goes through here.
    /// One failing call doesn't stop the others: they have left already.
    public func callInOrder(_ calls: [(method: String, payload: JSONObject)]) async -> [Result<JSONObject, Error>] {
        guard !calls.isEmpty else { return [] }
        guard let t = task, state == .connected else {
            return calls.map { _ in .failure(RexError.unsent("not connected")) }
        }
        let revision = negotiatedRevision
        let replies = await withCheckedContinuation { (done: CheckedContinuation<[Result<DecodedJSON, Error>], Never>) in
            var results = [Result<DecodedJSON, Error>?](repeating: nil, count: calls.count)
            var left = calls.count
            func finish(_ i: Int, _ r: Result<DecodedJSON, Error>) {
                results[i] = r
                left -= 1
                if left == 0 { done.resume(returning: results.map { $0! }) }
            }
            for (i, c) in calls.enumerated() {
                if let e = Self.tooNew(c.method, for: revision) {
                    finish(i, .failure(e))
                } else {
                    send(c.method, c.payload, on: t) { finish(i, $0) }
                }
            }
        }
        return replies.map { r in r.map { $0.value as? JSONObject ?? [:] } }
    }

    /// `revision_too_low`, never sent, for a method this connection's revision doesn't have.
    private static func tooNew(_ method: String, for revision: Int) -> RexError? {
        let needs = RexAPI.minimum(for: method)
        guard revision < needs else { return nil }
        var e = RexError(code: "revision_too_low", message: "\(method) needs API revision \(needs).", status: 400)
        e.neverSent = true
        return e
    }

    /// `message_too_large`, never sent, for a request of `bytes` over the server's `limit`. Not
    /// `neverSent`: that tells a caller it may send the request again, which can't help this one.
    /// Input counts it as refused and drops it; nothing that `TerminalStream` cuts gets here.
    nonisolated static func tooLarge(_ method: String, bytes: Int, limit: Int) -> RexError? {
        guard bytes > limit else { return nil }
        return RexError(code: "message_too_large",
                        message: "\(method) is \(bytes) bytes, over the server's limit of \(limit).", status: 413)
    }

    /// Calls that a program answers, a script or a person: their time says nothing of the link.
    private static let askingAProgram: Set<String> = ["client.perform", "client.action", "client.key"]

    /// Registers `answer` for a new request and hands the request to the socket, in this turn.
    /// A request over `maxMessageBytes` is answered at once with `message_too_large` and never
    /// leaves. `URLSessionWebSocketTask` sends each message whole, in one frame, and offers no
    /// fragments, so a ping waits behind a message on its way: the requests stay small instead
    /// (the largest, typed input, is cut to 64 KiB writes by `TerminalStream`).
    private func send(_ method: String, _ payload: JSONObject?, isGated: Bool = false, on t: any ControlSocket,
                      answer: @escaping (Result<DecodedJSON, Error>) -> Void) {
        nextID += 1
        let id = String(nextID)
        var req: JSONObject = ["type": "request", "id": id, "method": method]
        if let payload { req["payload"] = payload }
        let text = JSONCodec.encode(req)
        // Over the limit the server would close the connection with 1009, failing every call
        // out and every stream with it. Only this request fails, here.
        if let e = Self.tooLarge(method, bytes: text.utf8.count, limit: maxMessageBytes) {
            answer(.failure(e))
            return
        }
        pending[id] = answer
        let long = BlockCall.answersAtLength(method, payload), asksProgram = Self.askingAProgram.contains(method)
        // The time of those two kinds of read is their own.
        let counts = isGated && !long && !asksProgram
        sentAt[id] = Sent(at: clock.now, long: long, left: clock.uptime, asksProgram: asksProgram, isGated: counts)
        if counts { measure { $0.leaves(id) } }
        armWatchdog()
        t.send(.string(text)) { err in
            guard let err else { return }
            Task { @MainActor in
                // The socket didn't take the message, so the server never saw it, unless the socket
                // says otherwise. (A request that was sent and then lost its connection fails in
                // `failAll`.)
                if let c = self.pending.removeValue(forKey: id) {
                    self.sentAt[id] = nil
                    if let lost = err as? SendFateUnknown {
                        c(.failure(RexError.local(lost.reason.localizedDescription)))
                    } else {
                        c(.failure(RexError.unsent(err.localizedDescription)))
                    }
                }
            }
        }
    }

    /// Sends a request and doesn't wait for its answer, which is dropped when it comes. The
    /// message is handed to the socket before this returns, in the caller's turn of the main
    /// actor. For answers the server asked for (`client.reply`), where nothing can be done about
    /// a failure. Returns false when there is no connection to send on.
    @discardableResult
    public func post(_ method: String, _ payload: JSONObject) -> Bool {
        guard let t = task, state == .connected else { return false }
        nextID += 1
        let req: JSONObject = ["type": "request", "id": String(nextID), "method": method, "payload": payload]
        let text = JSONCodec.encode(req)
        guard Self.tooLarge(method, bytes: text.utf8.count, limit: maxMessageBytes) == nil else { return false }
        t.send(.string(text)) { _ in }
        return true
    }

    /// Calls a block method: payload is `{session_id, block_id, args}`. `creator` is the block's,
    /// for a terminal method on a pane that may not be a shell (`BlockCall`).
    @discardableResult
    public func blockCall(_ method: String, session: String, block: String, creator: String = "",
                          args: JSONObject = [:]) async throws -> JSONObject {
        let r = BlockCall.request(method, creator: creator, session: session, block: block, args: args)
        return try await call(r.method, r.payload)
    }
}
