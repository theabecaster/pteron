import GlanceModel
import SwiftUI
import RexKit

struct SessionEntry: Identifiable, Equatable {
    var id: String
    var label: String
}

/// One block's metadata, observed on its own.
@MainActor
@Observable
final class BlockMetaBox {
    var value: BlockMeta?
}

/// The parts of a block's metadata that both a read and a live event can set.
struct MetaFields: OptionSet {
    let rawValue: Int
    static let statuses = MetaFields(rawValue: 1)
    static let title = MetaFields(rawValue: 2)
    static let foreground = MetaFields(rawValue: 4)

    /// What a block event of this name sets.
    static func set(byBlockEvent name: String) -> MetaFields {
        switch name {
        case "title_changed": return .title
        case "process_changed": return .foreground
        case "program_status_changed", "program_status_removed": return .statuses
        default: return []
        }
    }
}

/// What live events said of a block while a metadata read is out.
struct MetaHeard {
    var fields: MetaFields = []
    /// The status records they set or removed: one event tells of its own records only, so the
    /// read's answer still holds for the others.
    var records: Set<String> = []
}

/// `server.meta[blockID]` reads and writes a block's metadata through its own observable box.
@MainActor
struct MetaTable {
    let server: ServerConnection

    subscript(id: String) -> BlockMeta? {
        get { server.metaBox(id).value }
        nonmutating set {
            let box = server.metaBox(id)
            // Also for metadata that reads the same: the agent may have changed state and back.
            server.reports.set(id, AgentReport(newValue, run: server.run(id)))
            guard box.value != newValue else { return }
            let old = box.value
            box.value = newValue
            server.paneNames.set(id, PaneNameParts(newValue))
            server.typingAids.metaChanged(id, from: old, to: newValue)
            // A reason alone counts too: a permission that becomes a question reaches the pickers.
            // So does another result in the same state: the agent worked in between, unseen here.
            if old?.agentKind != newValue?.agentKind || old?.provenKind != newValue?.provenKind || old?.topStatus?.state != newValue?.topStatus?.state
                || old?.waitingWhy != newValue?.waitingWhy || old?.exited != newValue?.exited
                || old?.result != newValue?.result {
                server.agentsMayHaveChanged()
            }
        }
    }
}

struct HostEntry: Identifiable, Equatable {
    var id: String
    var label: String
    var endpoints: [String]
}

/// Where an agent runs and what it is doing, without the details that change all the time.
struct AgentKey: Equatable, Identifiable {
    var id: String { blockID }
    var sessionID: String
    var windowID: String
    var blockID: String
    var kind: AgentKind?
    /// The agent as far as a key may rest on it (`BlockMeta.provenKind`).
    var provenKind: AgentKind? = nil
    var state: String?
    /// What it waits for while blocked (`BlockMeta.waitingWhy`): "permission", "question", "auth".
    var why: String? = nil
    /// The pane's program has exited (`BlockMeta.exited`); the agent's last state may still stand.
    var exited = false
    /// Which result it shows while done or failed (`BlockMeta.result`).
    var result: ResultRef? = nil
}

/// Names one result of an agent: the report in which its status record finished or failed. The
/// server gives such a report no id, only when it came, so a server that says no time has none.
struct ResultRef: Codable, Hashable, Sendable {
    /// The status record's id; empty for the pane's root record.
    var record: String
    /// The report's `updated_at`, as the server wrote it.
    var at: String
}

extension BlockMeta {
    /// The result its row shows: the top record's, when that finished or failed.
    var result: ResultRef? {
        guard let top = topRecord, ProgramStatus.isResult(top.status.state), let at = top.status.reportedAt else { return nil }
        return ResultRef(record: top.id, at: at)
    }
}

/// A computer from a server's host list that isn't saved in the app, for the sidebar.
struct KnownHost: Identifiable, Equatable {
    var id: String
    var label: String
    /// Its address, when it can be told (`PairingCode.candidate`).
    var candidate: PairingCode.Candidate?

    /// Every listed host that isn't a saved server, by name or by address, once each.
    static func unsaved(_ servers: [(config: ServerConfig, hosts: [HostEntry])]) -> [KnownHost] {
        let configs = servers.map(\.config)
        let names = Set(configs.map { $0.name.lowercased() })
        var seen = Set<String>()
        var out: [KnownHost] = []
        // The sample computer's host list names only itself, under no name of the app's.
        for (config, hosts) in servers where !SampleComputer.isSample(config.id) {
            for h in hosts {
                let key = h.label.lowercased()
                guard !names.contains(key), !seen.contains(key) else { continue }
                let candidate = ServerConfig.url(from: config.url).flatMap {
                    PairingCode.candidate(label: h.label, endpoints: h.endpoints, listedBy: $0)
                }
                if let candidate, PairingCode.existing(candidate.url, in: configs) != nil { continue }
                seen.insert(key)
                out.append(KnownHost(id: h.id.isEmpty ? key : h.id, label: h.label, candidate: candidate))
            }
        }
        return out
    }
}

/// Everything known about one Rex server: its sessions, their layouts, and live block metadata.
///
/// Sync rules, kept simple:
/// - The server is the truth. A full resync (sessions, views, meta) replaces local state on first
///   connect, on every reconnect, on return to the foreground and when an event `seq` gap shows we
///   missed something. Every action ends by re-reading the server's view of the session.
/// - The UI stays calm: per-block events are coalesced into one update per ~150 ms, a status is held
///   on screen for at least a second (a new "blocked" shows at once), and connection drops only show
///   once they last more than five seconds (`phaseGrace`).
/// - Offline holds still. `RexControl` retries in the background, but a retry never shows as
///   "connecting" once the server is offline; only a real connection leaves `.offline`. The problem
///   shown changes only through `ProblemGate`, so alternating errors don't swap the message.
///   While every computer is silent together, a silent server says that instead of its own
///   problem (`ConnectionProblem.under`, `tunnelNoticeChanged`).
/// - Waking up isn't a problem. A drop around a trip to the background is held for a few seconds
///   after the return (`ForegroundWake`) while the connection is made again: `phase` stays
///   `.online`, `waking` is set, and the offline screen shows only if the hold runs out.
@MainActor
@Observable
final class ServerConnection: Identifiable {
    enum Phase: Equatable {
        case idle
        /// The first attempt since start. Retries after a failure stay `.offline`.
        case connecting
        case online
        case offline(ConnectionProblem)

        var problem: ConnectionProblem? {
            if case .offline(let p) = self { return p }
            return nil
        }
    }

    let config: ServerConfig
    nonisolated var id: UUID { config.id }
    let control: RexControl
    /// What each hardware key does: Rex's defaults under the user's init.lua (`client.keymap`).
    @ObservationIgnored let keymap: KeymapStore
    /// In-app agent alerts and haptics; shared by every server.
    @ObservationIgnored let notifier: AgentNotifier
    /// Push registration with this server's Beacon.
    @ObservationIgnored weak var push: PushRegistrar?
    /// What Changes asks this computer (docs/changes.md).
    @ObservationIgnored private(set) lazy var changes = ChangesChannel { [weak self] in await self?.askChanges($0, $1) }
    @ObservationIgnored let prefs: Prefs
    /// Counts successful connections, so per-connection work (push registration) can tell a new
    /// connection from a resync.
    @ObservationIgnored private(set) var connectionSerial = 0
    /// The panes that are told when their owner changes (`block_owner_changed`).
    @ObservationIgnored let ownerChanges = OwnerChanges()
    /// The panes that are told when the keyboard aids of their program change (`TypingAids`).
    @ObservationIgnored let typingAids = TypingAidsWatch()
    /// What this server can do: its API revision, its creators, and what probes found.
    @ObservationIgnored let capabilities = ServerCapabilities()
    /// What to read again when the server drops an oversized event (`recover(dropped:)`).
    @ObservationIgnored let router = EventRouter()
    /// Who answers the server's questions; by default nobody, and each is declined.
    @ObservationIgnored let prompts = PromptHook()

    /// Connection state for the UI. A drop from online shows only after it lasts `phaseGrace`.
    var phase: Phase = .idle
    var sessions: [SessionEntry] = [] {
        didSet {
            agentsMayHaveChanged()
            sessionsConfirmed()
        }
    }
    var views: [String: SessionView] = [:] {
        didSet {
            agentsMayHaveChanged()
            if !pendingOrder.tabs.isEmpty { releaseTabHolds() }
            // A tab that moved to another session is followed before anything takes it for closed.
            noteTabMoves(from: oldValue)
            if !transfers.isEmpty { releaseTransfers() }
            viewsChanged?(self, oldValue)
        }
    }
    /// The server gave these sessions, or these views, again or anew: what waits for that lets go.
    private func sessionsConfirmed() {
        if pendingOrder.sessions != nil { releaseSessionHold() }
    }
    private func viewsConfirmed() {
        if !pendingOrder.tabs.isEmpty { releaseTabHolds() }
        if !transfers.isEmpty { releaseTransfers() }
    }
    /// Told of every change to `views`, with the views before it, in the same turn: the app moves
    /// off a tab that closed before anything draws the empty state (`CloseNext`).
    @ObservationIgnored var viewsChanged: (@MainActor (ServerConnection, [String: SessionView]) -> Void)?
    /// A sidebar drag's new order, shown until the server's lists agree (`PendingOrder`).
    var pendingOrder = PendingOrder()
    /// Each pane's agent and program, for its name in menus: a title change writes nothing here.
    @ObservationIgnored let paneNames = BlockBoxTable<PaneNameParts>()
    /// Every agent's place, kind and state, in sidebar order. It changes only when an agent comes,
    /// goes, moves or changes kind or state, so the Agents list and the waiting count don't
    /// re-render for a title, directory or progress change in some pane.
    private(set) var agentKeys: [AgentKey] = []
    @ObservationIgnored private var agentKeysPending = false
    /// Live per-block metadata. Each block has its own observable box, so a status change in one pane
    /// only re-renders the views that read that pane (not every view that touches the server).
    var meta: MetaTable { MetaTable(server: self) }
    var hosts: [HostEntry] = []
    var hostName: String?
    /// What the server was built for (`server.version`), such as darwin_arm64: the sidebar's OS glyph.
    var platform: String?
    /// Who the server belongs to and which login it took this iPhone for (`server.status`,
    /// `server.whoami`). Decides whether to offer installing the helper there.
    var identity: ServerIdentity?
    var lastError: String?
    /// The user asked to try again and that attempt hasn't finished: the offline screen's feedback.
    var retrying = false
    /// The first full sync since the latest connect has finished, so sessions are loaded. The offline
    /// screen stays up until then, instead of flashing an empty sidebar.
    var synced = false
    /// Every agent's state has been read since the latest thing that could have made it stale: a
    /// connect, a resync that was asked for, a trip to the background. `synced` comes earlier, when
    /// the tabs are in and the states are not. Until this is true, "no agent is waiting here" is
    /// not known. Read by `AppModel.openWaiting`, which polls it; no view observes it.
    @ObservationIgnored private(set) var agentsCurrent = false
    /// Every agent's state has been read on this connection: false from the moment a connection
    /// starts, is made or drops until the first full read after it (`agentsWereRead`). A resync
    /// while connected leaves it as it is, so the pickers' state badges don't blink off and on
    /// at every resync, as the sidebar's tab badges don't. Observed, unlike `agentsCurrent`:
    /// the pickers show a session's state only while it is true (`agentStatesKnown`).
    private(set) var statesLoaded = false
    /// Whether the sessions' agent states can be shown as they are: online, synced, not waking,
    /// and read since the latest connect. Otherwise the keys may be from before a drop.
    var agentStatesKnown: Bool { phase == .online && synced && !waking && statesLoaded }
    /// Panes whose statuses the first full read after a connect couldn't read. `meta` still holds
    /// records from before the connect for them, which may be stale. The pickers leave them out
    /// (`SessionState.shown`) until a status read of the pane answers and is applied: only a
    /// read returns every record, where an event changes one reporter's. A status event for
    /// such a pane asks for that read (`rereadStatuses`). Emptied when a connection starts, is
    /// made or drops; a sync drops the panes that are gone. A read that fails later, while the
    /// states are loaded, adds nothing: the pane was read on this connection and events keep
    /// it. Observed; only the pickers and `AwakeWatcher` read it.
    private(set) var unreadStates: Set<String> = []
    /// Panes of `unreadStates` whose statuses were read, taken out of it together with the
    /// `agentKeys` that holds them, so a picker never shows a pane's old key as new.
    @ObservationIgnored private var statusesKnown: Set<String> = []
    /// Panes with a status read of their own under way (`rereadStatuses`).
    @ObservationIgnored private var statusRereads: [String: StatusReread] = [:]

    /// A pane's status read of its own: the connection it belongs to and its number among all
    /// reads (`nextMetaRead`).
    private struct StatusReread {
        let serial: Int
        let read: Int
        /// `frontDoubts` as it was asked.
        let doubts: Int
        /// The records that events named while it was out, as in `MetaHeard`.
        var records: Set<String> = []
    }
    /// Every agent's state has just been read, or while they were all known one changed or a pane
    /// left `unreadStates`. AppModel sets it, to clear notifications that no longer hold
    /// (`NotificationTidier`) and to keep the results seen (`SeenResults`).
    @ObservationIgnored var agentsKnown: (@MainActor () -> Void)?
    /// What a pane waits for has another report, also when it says the same as before. AppModel
    /// sets it, so the snapshot names the newest one (`GlanceSnapshot.Agent.at`): nothing on
    /// screen changes for it, and an action that names an older report is refused.
    @ObservationIgnored var waitReported: (@MainActor () -> Void)?
    /// A pane's title says something else, or another process is in front. AppModel sets it, for
    /// the share sheet's list; an agent's spinner in its title doesn't count.
    @ObservationIgnored var paneRenamed: (@MainActor () -> Void)?
    /// An agent said the same result again: the pane, the result it shows and the newest report of
    /// it. The pane goes on showing the first, so nothing draws again; a later full read gives the
    /// newest one, which is no new result either (`SeenResults`).
    @ObservationIgnored var resultRepeated: (@MainActor (_ block: String, _ shown: ResultRef, _ newest: ResultRef) -> Void)?
    /// The newest report of a result that was said again, by pane and record, beside the one the pane
    /// goes on showing. Observed, for the one screen that is about that very report.
    var saidAgain: [String: [String: (shown: String, newest: String)]] = [:]
    /// A pane's statuses were heard or read, or its program ended (`PendingTasks`). AppModel sets it.
    @ObservationIgnored var paneNews: (@MainActor (ServerConnection, _ block: String, BlockMeta) -> Void)?
    /// New Task's look for agents on the latest connection it was made on (`agentLook()`).
    @ObservationIgnored var lastAgentLook: AgentLook?
    /// New Task's reads of folders and programs, four out at a time however many sheets ask. One
    /// that is no longer waited for keeps its place until it ends.
    @ObservationIgnored let taskReads = CallGate(limit: 4)
    /// How often each pane's records were heard or read, so an action can tell that they changed
    /// and changed back (`LiveActionChannel`).
    @ObservationIgnored private(set) var statusNews: [String: Int] = [:]
    /// What each agent's row reports now, for its swipe's buttons (`AgentReport`). Its own table,
    /// written in the same turn as `meta`: the Agents list reads it for every row, and a title or
    /// a progress line writes nothing here.
    @ObservationIgnored let reports = BlockBoxTable<AgentReport>()
    /// Each pane's last change of state, as a number no pane had before (`AgentReport.Run`), so one
    /// that was forgotten (`forgetGonePanes`) and comes back never repeats a run.
    @ObservationIgnored private var stateChanges: [String: Int] = [:]
    @ObservationIgnored private var stateChangeCount = 0
    /// Which close the Undo notice may bring back, and the notice while it is up.
    @ObservationIgnored private var closeUndo = CloseUndo()
    @ObservationIgnored private var undoNotice: Notice.PlainID?
    /// The notice's button. Set by `AppModel`, which shows what comes back.
    @ObservationIgnored var undoAsked: (@MainActor (ServerConnection, CloseUndo.Token) -> Void)?
    /// The server refused a sync that named sessions: the next ones name none, for as long as the app runs.
    @ObservationIgnored private var namesNone = false
    /// The sessions the last launch saw here, while this one has seen none (`LastTabFile`).
    @ObservationIgnored var savedSessions: (@MainActor () -> [String])?
    /// The connection each session was last attached on.
    @ObservationIgnored private var attachedOn: [String: Int] = [:]
    /// Counts what makes the agent states stale, so a sync that began before the latest one
    /// doesn't call them current.
    @ObservationIgnored private var agentsStale = 0
    /// Offline was shown and the sessions haven't reloaded since. The offline screen stays up for
    /// this, saying the signal is back, so it hands over to the app in one step.
    var recovering = false
    /// The offline screen is up for this server.
    var showsOffline: Bool { phase.problem != nil || recovering }
    /// Whether the app says that the way to the computers is down (`TunnelSuspicion`). Set by
    /// `AppModel`; alone, a server never says it.
    @ObservationIgnored var tunnelShows: @MainActor () -> Bool = { false }
    /// Called when the control connection's state changed: what `TunnelSuspicion` reads may
    /// have changed with it. Set by `AppModel`.
    @ObservationIgnored var linkChanged: (@MainActor () -> Void)?
    /// The user asked something of this computer (Try Again, Reconnect, a pull to refresh, a
    /// new session, opening it): at a launch it starts now instead of waiting its turn.
    @ObservationIgnored var wanted: (@MainActor () -> Void)?
    /// Called when a sync has the sessions and tabs in for the first time on a connection.
    @ObservationIgnored var firstSynced: (@MainActor () -> Void)?
    /// The connection dropped around a trip to the background and is being made again, while
    /// `phase` stays `.online` (`ForegroundWake`). The title bar's Glide breathes meanwhile.
    var waking = false

    /// What an install of the helper on this server listens for. Set by `HelperSetupCenter`.
    @ObservationIgnored var setupSignals: ((SetupSignal) -> Void)?
    /// Sessions this app opened to install the helper. They are the installer's, not the user's
    /// work, so they are left out of `sessions` and `views`.
    @ObservationIgnored var hiddenSessions: () -> Set<String> = { [] }

    /// What reaches a helper install from the server.
    enum SetupSignal {
        /// A block event in any session, hidden ones included.
        case block(session: String, block: String, name: String, payload: JSONObject)
        /// The control connection dropped.
        case disconnected
        /// A sync finished: on first connect, on every reconnect and on return to the foreground.
        case ready
    }

    @ObservationIgnored fileprivate var metaBoxes: [String: BlockMetaBox] = [:]
    /// The phone's network, to classify failures and retry when it changes. Nil in tests.
    @ObservationIgnored private let network: NetworkWatch?
    @ObservationIgnored private var gate = ProblemGate()
    /// A drop from online waits out `phaseGrace` before it shows.
    @ObservationIgnored private var graceTask: Task<Void, Never>?
    @ObservationIgnored private var pendingProblem: ConnectionProblem?
    /// Holds drops around a trip to the background.
    @ObservationIgnored private var wake = ForegroundWake()
    /// Ends the hold when its grace has passed.
    @ObservationIgnored private var wakeTask: Task<Void, Never>?
    @ObservationIgnored private var retryStarted = Date.distantPast
    @ObservationIgnored private var retryEnd: Task<Void, Never>?
    #if DEBUG
    /// `-simulateOffline`: shown instead of connecting.
    @ObservationIgnored private var simulated: ConnectionProblem.Kind?
    #endif
    @ObservationIgnored private var refreshScheduled: Set<String> = []
    /// `refreshView`s scheduled or under way.
    @ObservationIgnored private(set) var viewReads = 0
    /// Sessions whose layout changed on the server and hasn't been read since, each with the number
    /// of its last change: a pane there may have closed or moved (`layoutKnown`).
    @ObservationIgnored private var layoutChanges: [String: Int] = [:]
    @ObservationIgnored private var layoutChange = 0
    @ObservationIgnored private var started = false
    // Resync bookkeeping.
    @ObservationIgnored var lastSeq = 0
    /// The sync that is due after its pause (`scheduleResync`).
    @ObservationIgnored private var resyncTask: Task<Void, Never>?
    @ObservationIgnored var syncing = false
    @ObservationIgnored private var syncAgain = false {
        didSet { if syncAgain { looksAgain() } }
    }
    /// The connection (`connectionSerial`) the last full read was made on, while nothing has put
    /// it in doubt: nil from when a sync is asked for until one has read everything.
    @ObservationIgnored private var wholeRead: Int?
    /// A sync has brought this connection's sessions and tabs.
    @ObservationIgnored private var listed = false
    /// A read of the sessions, a pane or the hosts failed since the last sync began:
    /// what shows may be old.
    @ObservationIgnored var readFailed = false
    /// Counts returns and leaves, so only the newest return's pong is heard.
    @ObservationIgnored private var returns = 0
    @ObservationIgnored var touchedBlocks: Set<String> = []
    @ObservationIgnored var touchedSessions: Set<String> = []
    @ObservationIgnored var sessionNews = SessionNews()
    @ObservationIgnored var creatorsTask: Task<Void, Never>?
    /// Counts creator reads, so only the newest one's answer is used.
    @ObservationIgnored private var creatorsRead = 0
    /// A read for `creatorsChanged` is about to start.
    @ObservationIgnored private var creatorsDue = false
    /// Blocks whose dropped event waits for one metadata read (`recover(dropped:)`), with their session.
    @ObservationIgnored var droppedBlocks: [String: String] = [:]
    @ObservationIgnored var droppedBlocksTask: Task<Void, Never>?
    /// What live events changed in each block while a metadata read is out, per read, so the
    /// read's older answer doesn't replace it. Each read has all of its blocks here.
    @ObservationIgnored var metaReads: [Int: [String: MetaHeard]] = [:]
    @ObservationIgnored private var nextMetaRead = 0
    /// The newest read of each block whose answer was taken, by its number: of its statuses, and of
    /// its title and program. An older read that answers later is refused.
    @ObservationIgnored private var takenReads: [String: (statuses: Int, rest: Int)] = [:]
    /// What of each pane's program is known on this connection: its foreground program read or
    /// heard, and all of its statuses as the server gave them. A failed read, or an event that
    /// never came whole, takes it away again. Read by `agentInFront`.
    @ObservationIgnored var knownMeta: [String: MetaFields] = [:]
    @ObservationIgnored var frontDoubts = FrontDoubts()
    func metaKnown(_ bid: String) -> Bool { knownMeta[bid]?.isSuperset(of: [.foreground, .statuses]) == true }
    /// On a slow link only so many of a sync's reads are under way at once (`CallGate`), four at first and as many as
    /// the link shows that it takes (`RexControl.callWidth`, followed live): one call for each session, three for
    /// each pane and one for each pane's ports don't go out in one turn there. On a fast link nothing goes
    /// through it. What the user does never waits here.
    @ObservationIgnored let syncCalls = CallGate(isMeasured: true)
    /// When predicted echo is on for this computer's panes: the round trip of the writes typing
    /// makes, shared by its panes because they share the control connection (`EchoGate`). It
    /// starts again on every connect and every change of route (`EchoGate.follow`).
    @ObservationIgnored let echoGate = EchoGate()
    /// Whether reads that start now go through `syncCalls`. Asked once where a batch of reads starts: one that
    /// began at the gate stays there when the link turns out to be fast, and the gate is then wide open.
    var gatesSync: Bool { control.linkIsSlow }
    /// On a slow link a sync's reads for anything but the panes on screen wait for those panes' first
    /// screens: so much of the wait is left on this connection, or the one being made. It runs by the clock from the
    /// connection's first wait on, once for all of its syncs.
    var holdLeft: Duration {
        guard !holdIsOver else { return .zero }
        return max(.zero, Self.longestHold - (holdBegan.map { holdNow() - $0 } ?? .zero))
    }
    @ObservationIgnored private var holdBegan: ContinuousClock.Instant?
    /// Nobody waits any more (`readNow`).
    @ObservationIgnored private var holdIsOver = false
    /// The hard end of the wait, and how much of it only a first screen that is arriving gets: the reads would go in
    /// front of its last bytes, and a stream that brings nothing holds them no longer than this.
    static let longestHold: Duration = .seconds(6)
    static let arrivingHold: Duration = .seconds(3)
    /// How long of it goes by with no pane up yet, as right after the tabs came in.
    static let mountWait: Duration = .milliseconds(500)
    static let holdStep: Duration = .milliseconds(50)
    /// The wait's clock. Tests put their own here.
    @ObservationIgnored var holdNow: @MainActor () -> ContinuousClock.Instant = { .now }
    /// On a slow link the tabs of the open session, which the person may go to next, load before the computer is asked
    /// for anything that isn't about them (`TabsAhead.wantsLink`). The longest the syncs of one connection wait for them,
    /// by the clock from the first wait on.
    @ObservationIgnored var loadsAhead: (@MainActor () -> Bool)?
    static let aheadHold: Duration = .seconds(8)
    @ObservationIgnored private var aheadBegan: ContinuousClock.Instant?
    @ObservationIgnored private var aheadWait: CheckedContinuation<Void, Never>?
    /// A wait of either kind, or a step of one. Tests end it.
    @ObservationIgnored var holdSleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// A sync on a slow link keeps the ports' reads for its end, whoever asks for them meanwhile.
    @ObservationIgnored var portsHeld = false
    /// The panes that came while a sync has yet to ask for the panes' metadata, which it then asks for theirs
    /// too. Nil at any other time.
    @ObservationIgnored private var panesForSync: Set<String>?

    /// The person went for something a sync reads: it waits for no pane, on this connection or the one being made.
    func readNow() {
        holdIsOver = true
        looksAgain()
    }

    /// A full read may be asked for: the connection is up and the app is in front. Without either the next
    /// connection's sync reads, or the return's.
    private var maySync: Bool {
        control.state == .connected && (!control.suspended || control.policy.worksInBackground)
    }

    /// Whether a read the app makes by itself for connection `serial` may leave now. Not when another sync was
    /// asked for: that one reads it again.
    func mayRead(on serial: Int) -> Bool { serial == connectionSerial && maySync && !syncAgain }

    /// Whether a sync asks for anything more: asked before each of its steps, and by what waited its turn at the gate.
    private func goesOn(_ sync: Sync) -> Bool { mayRead(on: sync.connection) }

    /// Waits until no pane owes its first screen. False when the sync is to ask for nothing more.
    private func firstScreens(_ sync: Sync) async -> Bool {
        while goesOn(sync), holdLeft > .zero, control.linkIsSlow,
              holdLeft > Self.arrivingHold ? control.firstScreenOwed ?? (holdLeft > Self.longestHold - Self.mountWait)
              : control.linkIsMeasuredSlow && control.firstScreenArrives {
            holdBegan = holdBegan ?? holdNow()
            await holdSleep(Self.holdStep)
        }
        return goesOn(sync)
    }

    /// Waits for the loads of the open session, behind the first screens. False when the sync is to ask for nothing more.
    private func tabsAhead(_ sync: Sync) async -> Bool {
        while goesOn(sync), !holdIsOver, control.linkIsSlow, loadsAhead?() == true {
            let began = aheadBegan ?? holdNow(), sleep = holdSleep
            aheadBegan = began
            let left = Self.aheadHold - (holdNow() - began)
            guard left > .zero else { break }
            let end = Task { @MainActor [weak self] in
                await sleep(left)
                if !Task.isCancelled { self?.looksAgain() }
            }
            await withCheckedContinuation { aheadWait = $0 }
            end.cancel()
        }
        return goesOn(sync)
    }

    /// Something changed for a sync that waits for the loads: they are over, its time is, or it is to ask for nothing more.
    func looksAgain() {
        aheadWait?.resume()
        aheadWait = nil
    }

    /// The session of the tab on screen, when it is on this computer: a sync reads it first.
    @ObservationIgnored var shownSession: (@MainActor () -> String?)?

    /// `items` with those of the session on screen first, the rest in their order.
    nonisolated static func shownFirst<T>(_ items: [T], shown: String?, session: (T) -> String) -> [T] {
        guard let shown else { return items }
        return items.filter { session($0) == shown } + items.filter { session($0) != shown }
    }
    @ObservationIgnored var sessionListTask: Task<Void, Never>?
    /// Counts what makes a session list read out of date: a session event, or a full sync. Only a
    /// read that saw no change after it began is applied, so an older list never lands last.
    @ObservationIgnored var sessionListGeneration = 0
    /// A session list that was asked for after the sync under way began is in: its order is the newer one.
    @ObservationIgnored var listIsNewer = false
    /// Another read is owed: an event came while one was out.
    @ObservationIgnored var sessionListAgain = false
    /// The latest session drag's call, which the next one waits for (`session.move` isn't ordered).
    @ObservationIgnored var sessionMoveTask: Task<Void, Never>?
    /// Counts the drags whose order is held, so only the newest one's answer sets the release.
    @ObservationIgnored var nextOrderToken = 0
    /// The tabs this iPhone is moving to another session, by tab, until both sessions' views
    /// show the move (`TabTransfer`). Applied wherever a view lands (`TabTransfer.reconcile`).
    @ObservationIgnored var transfers: [String: TabTransfer] = [:]
    /// The panes of those tabs: the `block_closed` the session they leave sends for each is no
    /// close, so what the app keeps for a pane stays.
    @ObservationIgnored var transferring: Set<String> = []
    /// Tabs that left every view lately, with the session they left, so a tab that shows up in
    /// another session a moment later is known to have moved there (`TabMoves`).
    @ObservationIgnored var departedTabs: [String: (session: String, at: Date)] = [:]
    /// The tabs on screen, kept in their session's view for a short wait after that view lost them,
    /// for another client's move to show them elsewhere (`LeavingTab`). By tab.
    @ObservationIgnored var leaving: [String: LeavingTab] = [:]
    /// Tabs a `window_created` says another client is moving, by tab (`TabArrival`).
    @ObservationIgnored var arrivals: [String: TabArrival] = [:]
    /// Whether New Window's key is the app's now (`PaneSupport.windows`). Set by `AppModel`.
    @ObservationIgnored var opensWindows = false {
        didSet { if opensWindows != oldValue { panesSupportChanged() } }
    }
    /// The tabs of this computer on screen, one for each of the app's windows at most. Set by `AppModel`.
    @ObservationIgnored var shownTabs: (@MainActor () -> [(session: String, window: String)])?
    /// A tab moved to another session of this computer, by this iPhone or any other client. Told
    /// in the turn the views show it, before `viewsChanged`. Set by `AppModel`.
    @ObservationIgnored var tabMoved: (@MainActor (ServerConnection, TabMoves.Move) -> Void)?
    /// The tabs of this computer whose saved text a window shows now (`WindowModel.saved`). Set by
    /// `AppModel`.
    @ObservationIgnored var savedTabs: (@MainActor (ServerConnection) -> [Selection])?
    /// This iPhone's move of a tab began or failed, with the tab's panes. Set by `AppModel`.
    @ObservationIgnored var tabMoving: (@MainActor (ServerConnection, TabMoves.Moving) -> Void)?
    // Coalescing and status hold.
    @ObservationIgnored var pendingMeta: [String: BlockMeta] = [:]
    @ObservationIgnored var statusShownAt: [String: Date] = [:]
    @ObservationIgnored var flushTask: Task<Void, Never>?
    /// Each pane's progress bar (OSC 9;4). Its own table and flush, never `meta`: a report
    /// re-renders only the rings that read the pane, and the meta flush keeps its pace.
    @ObservationIgnored let progress = BlockBoxTable<TermProgress>()
    /// Reports since the last progress flush, newest per block; `.value` nil is a removal.
    @ObservationIgnored var pendingProgress: [String: PendingProgress] = [:]
    /// When each block last reported progress, equal reports included. A bar with no report for
    /// `progressStale` goes, as Ghostty's does.
    @ObservationIgnored var progressSeen: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored var progressFlushTask: Task<Void, Never>?
    @ObservationIgnored var progressSweepTask: Task<Void, Never>?
    /// When each block last lost an OSC 7501 record: its notices count as an agent's a while longer.
    @ObservationIgnored var statusRemovedAt: [String: ContinuousClock.Instant] = [:]
    /// Each block's latest notice text and when it came, so a repeat is dropped before it waits.
    @ObservationIgnored var noticeTexts: [String: NoticeText] = [:]
    /// How many of each block's notices wait out `noticeWait` now.
    @ObservationIgnored var noticesInWait: [String: Int] = [:]
    /// Each local terminal's listening ports (`ServerConnection+Ports.swift`). Its own table, so a
    /// change re-renders only the views that read that pane's list.
    @ObservationIgnored let ports = BlockBoxTable<PortList>()
    /// `ports_changed` lists since the last flush, newest per block.
    @ObservationIgnored var pendingPorts: [String: PortList] = [:]
    /// Panes on screen: their ports are read first.
    @ObservationIgnored var portWatch: [String: PortWatch] = [:]
    /// The connection each pane's ports were last read on (or an event gave them on).
    @ObservationIgnored var portsRead: [String: Int] = [:]
    /// The ports list's rows, in sidebar order: set only when they change, so the sidebar and
    /// the palette read ports here and never walk the lists.
    var portRows: [PortRow] = []
    /// The rows' ids alone, set only when a row comes or goes: what a machine's ports button and
    /// its list read, so a port that changes hands re-renders its own row and nothing else.
    var portRowIDs: [String] = []
    /// Whether there is any row: all a machine's ports button reads while it has none.
    var hasPortRows = false
    /// Where each row's port is, for a row to read its own pane's list.
    @ObservationIgnored var portRowPlaces: [String: PortRow] = [:]
    /// What waits for a pane to be on screen over a current screen (`whenPaneCurrent`).
    @ObservationIgnored var paneWaiters: [String: [@MainActor () -> Void]] = [:]
    /// Rows kept in the Ports group while their port is away: a Restart's, between its Ctrl-C
    /// and the port coming back (`PortActions`). `at`: where the row was in the list.
    @ObservationIgnored var heldPortRows: [String: (row: PortRow, at: Int)] = [:]
    /// When `block_created` named each block that hasn't reached a view yet.
    @ObservationIgnored var createdAt: [String: Date] = [:]
    /// The app's forwards to dev servers; set by `AppModel`.
    @ObservationIgnored weak var forward: PortForward?
    /// The fs blocks of folder transfers (`TreeBlocks`); set by `AppModel`.
    @ObservationIgnored weak var treeBlocks: TreeBlocks?
    /// What each listed port answered (`ServerConnection+PortProbe.swift`).
    @ObservationIgnored var portProbes = PortProbeBook()
    /// Each pane's ports that show nowhere for now: held for their probe, or no web page. Its
    /// own table, so the pane menu's row reads its pane's box and nothing else.
    @ObservationIgnored let portsHidden = BlockBoxTable<Set<Int>>()
    /// Panes whose port list is new since the probes last looked.
    @ObservationIgnored var freshPortLists: Set<String> = []
    /// Asks a port what it answers; set by `AppModel` (`PortForward.probe`). Nil: nothing is
    /// asked and every port shows, as before the probe.
    @ObservationIgnored var probePort: (@MainActor (PortForward.Target) async -> PortProbe.Verdict)?
    /// A test launch's session label (`-autoOpen <label>`): only that session's ports are asked,
    /// so a test never makes a tunnel in a session it didn't create. The others show unasked.
    @ObservationIgnored var probeOnly: () -> String? = { LaunchTab.autoOpen }
    /// Seconds on a steady clock, for the probes' hold; tests move it by hand.
    @ObservationIgnored var probeClock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    /// The one wake that shows a held port when its hold is up, and when it fires.
    @ObservationIgnored var probeWake: (task: Task<Void, Never>, at: Double)?

    /// A drop from online shows nothing for this long: most end sooner.
    static let phaseGrace: Double = 5.0
    /// "Trying…" stays up at least this long, so a fast failure still reads as an attempt.
    static let minRetryShow: Double = 0.9
    static let coalesce: Double = 0.15
    static let minStatusHold: Double = 1.0

    /// Recomputes `agentKeys` once, after the changes of this turn of the main actor.
    fileprivate func agentsMayHaveChanged() {
        guard !agentKeysPending else { return }
        agentKeysPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.agentKeysPending = false
            let keys = self.currentAgentKeys(), changed = keys != self.agentKeys
            if changed {
                self.agentKeys = keys
                self.rememberAgents()
            }
            // A pane that is read at last counts too, also when it holds the agent it did.
            let read = self.applyStatusesKnown()
            if changed || read, self.agentsCurrent { self.agentsKnown?() }
        }
    }

    /// The same agents as `agents`, without their titles and status lines.
    func currentAgentKeys() -> [AgentKey] {
        var keys: [AgentKey] = []
        for s in sessions {
            guard let v = views[s.id] else { continue }
            for w in v.windows {
                for b in w.allBlocks where b.isTerminal {
                    let m = metaBoxes[b.id]?.value ?? BlockMeta()
                    guard m.agentKind != nil || m.topStatus != nil else { continue }
                    keys.append(AgentKey(sessionID: s.id, windowID: w.id, blockID: b.id, kind: m.agentKind, provenKind: m.provenKind,
                                         state: m.topStatus?.state, why: m.waitingWhy, exited: m.exited, result: m.result))
                }
            }
        }
        return keys
    }

    /// A block's newest metadata, buffered or applied, without making it a box.
    func currentMeta(_ id: String) -> BlockMeta? {
        pendingMeta[id] ?? metaBoxes[id]?.value
    }

    fileprivate func run(_ id: String) -> AgentReport.Run {
        AgentReport.Run(seen: stateChanges[id] ?? stateChanged(id), missed: agentsStale)
    }

    @discardableResult
    private func stateChanged(_ id: String) -> Int {
        stateChangeCount += 1
        stateChanges[id] = stateChangeCount
        return stateChangeCount
    }

    /// The pane's report as last heard, which its row may not show yet.
    func newestReport(_ id: String) -> AgentReport? { AgentReport(currentMeta(id), run: run(id)) }

    /// A change of the pane's states may have been missed: what its row offered no longer stands.
    func stateMayHaveChanged(_ id: String) {
        stateChanged(id)
        reports.set(id, AgentReport(metaBoxes[id]?.value, run: run(id)))
    }

    /// An action read the pane's records. A state or a question other than the one last heard is a
    /// change like any the events bring, also when the pane is back as it was before they come.
    func actionRead(_ id: String, _ statuses: [String: ProgramStatus]) {
        let known = GlanceSource.current(currentMeta(id)), now = GlanceActions.current(statuses)
        guard known?.record != now?.record || known?.state != now?.state
                || (now?.state == ActionGuard.waiting && known?.fingerprint != now?.fingerprint) else { return }
        stateMayHaveChanged(id)
    }

    /// After a full read: lets go of what is kept for rows of panes that no session holds any more.
    private func forgetGonePanes() {
        let held = Set(views.values.flatMap { $0.windows.flatMap(\.allBlocks).map(\.id) })
        reports.removeAll { !held.contains($0) }
        stateChanges = stateChanges.filter { held.contains($0.key) }
        attachedOn = attachedOn.filter { views[$0.key] != nil }
    }

    fileprivate func metaBox(_ id: String) -> BlockMetaBox {
        if let b = metaBoxes[id] { return b }
        let b = BlockMetaBox()
        metaBoxes[id] = b
        return b
    }

    /// `deviceID` ends the client label (` #<id>`), which is how the helper recognizes this phone.
    /// `log`: the connection log, which gets this connection's state changes and retries.
    /// `governor`: what the app's servers share when they reconnect (the budget, the breaker).
    /// `control`: the connection to use instead of one to `config.url` (the sample computer's,
    /// `RexControl(sample:)`); nil for every real computer.
    init(config: ServerConfig, prefs: Prefs, notifier: AgentNotifier, push: PushRegistrar? = nil,
         network: NetworkWatch? = nil, deviceID: String, log: ConnectionLog? = nil,
         governor: ReconnectGovernor? = nil, control given: RexControl? = nil) {
        self.prefs = prefs
        self.config = config
        self.notifier = notifier
        self.push = push
        self.network = network
        control = given ?? RexControl(address: config.url, client: Self.client(deviceID: deviceID), governor: governor)
        keymap = KeymapStore(control: control)
        echoGate.follow(control)
        #if DEBUG
        // `-predict never|always` (testing): predicted echo off at any speed, or on and marked
        // as on a slow link whatever the round trip (docs/debug-args.md).
        switch UserDefaults.standard.string(forKey: "predict") {
        case "never": echoGate.forced = .off
        case "always": echoGate.forced = .slow
        default: break
        }
        #endif
        #if DEBUG || BENCH
        // `-netDelay <ms>` (testing): a simulated round-trip time on this server's calls and
        // terminal streams (docs/debug-args.md).
        let delay = UserDefaults.standard.integer(forKey: "netDelay")
        if delay > 0 { control.linkDelay = LinkDelay(roundTrip: .milliseconds(delay)) }
        #endif
        control.onEvent = { [weak self] seq, ev in self?.receive(seq: seq, event: ev) }
        // The log knows the server by its id alone: no name and no address.
        let reporter = log.map { ConnectionReporter(log: $0, server: ConnectionDiagnostics.key(config)) }
        control.onStateChange = { [weak self] st in
            reporter?.changed(st)
            self?.controlChanged(st)
        }
        control.onRetryScheduled = { reporter?.retryScheduled(after: $0) }
        control.onAttempt = { LinkMarks.mark("dial"); reporter?.attempt($0) }  // PERF: the mark
        control.onDormant = { reporter?.wentDormant() }
        control.onNote = { reporter?.note($0) }
        syncCalls.limit = control.callWidth
        control.onCallWidth = { [weak self] in self?.syncCalls.limit = $0 }
        // No method reads a progress bar back: a dropped report clears it until the next one.
        router.on(blockEvent: "progress_report") { [weak self] _, bid in self?.dropProgress(bid) }
        // The list is read back.
        router.on(blockEvent: "ports_changed") { [weak self] sid, bid in self?.portsDropped(session: sid, bid) }
    }

    /// Who this app is, as a connection says it: the label ends with the device id (` #<id>`).
    static func client(deviceID: String) -> ClientInfo {
        ClientInfo(
            name: Brand.appName,
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            label: PushIdentity.clientLabel(deviceName: UIDevice.current.name, deviceID: deviceID))
    }

    /// The sample computer (`SampleComputer`): a made-up computer inside the app.
    nonisolated var isSample: Bool { SampleComputer.isSample(id) }

    // MARK: Connection

    /// Turns the socket's state into the phase on screen. Called for every attempt, so it must stay
    /// cheap and must not change `phase` unless the screen should change.
    private func controlChanged(_ st: RexControl.State) {
        // The closes a server can undo are one connection's.
        retireUndo()
        // A connection that starts, is made or drops: the states known are from before it.
        statesWentStale()
        if st != .connected { prompts.onDropped?() }
        switch st {
        case .connected:
            LinkMarks.mark("welcome")  // PERF
            connectionSerial += 1
            agentsWentStale()
            // Nothing reads the bars back, and reports from before may be stale.
            resetProgress()
            resetPorts()
            capabilities.connected(serial: connectionSerial, revision: control.negotiatedRevision,
                                   serverRevision: control.serverRevision, features: control.features)
            // The bootstrap's lists win over a drag's order from before.
            if !pendingOrder.isEmpty { pendingOrder = PendingOrder() }
            // Likewise a move's hold: the new connection's views say where the tab is.
            if !transfers.isEmpty { dropTransfers() }
            dropArrivals()
            // Events that happened while disconnected are lost: start from the server's state. Asked for in this
            // turn, before a pane's stream, or anything else that waited for the connection, can send.
            lastSeq = 0
            let sync = beginSync()
            Task { [weak self] in
                await self?.finish(sync)
                #if DEBUG
                if sync.connection == 1 { self?.dropForTesting() }
                #endif
            }
            panesSupportChanged()
            prompts.onConnected?(connectionSerial)
            #if DEBUG
            // To check on a device or simulator which revision a server gave this connection.
            NSLog("CONTROL_API negotiated=%d server=%d", control.negotiatedRevision, control.serverRevision)
            #endif
            show(.online)
            endRetry()
        case .connecting:
            // Only the first attempt shows. A retry while offline keeps the offline screen as it is.
            if phase == .idle { show(.connecting) }
        case .failed(let f):
            connectionEnded()
            lastError = f.message
            let snap = network?.snapshot ?? .unknown
            let p = ConnectionProblem.classify(f, network: snap)
            setupSignals?(.disconnected)
            if phase == .online,
               wake.failure(p.kind, answered: Self.answered(f), network: snap, now: Self.now()) == .hold {
                // Waking up: the tab stays as it was. The problem shows only if the hold runs out.
                pendingProblem = p
                // In the background nobody sees it; the mark's delay starts at the return (`beginWake`).
                if wake.state != .background, !waking { waking = true }
            } else if phase == .online {
                pendingProblem = p
                // It never showed anything, and nothing brings it back by itself.
                if control.retryStopped, !synced { show(.offline(worded(gate.observe(p)))) } else { waitOutDrop() }
            } else if graceTask == nil {
                show(.offline(worded(gate.observe(p))))
            } else {
                pendingProblem = p
            }
            endRetry()
        case .idle:
            connectionEnded()
            show(.idle)
        }
        linkChanged?()
    }

    /// The next connection's syncs wait for the panes again, unless this one never got that far.
    private func connectionEnded() {
        looksAgain()
        guard listed else { return }
        listed = false
        (holdBegan, aheadBegan, holdIsOver) = (nil, nil, false)
    }

    /// The problem as shown: the server's own, or the tunnel's while that shows and this server
    /// is silent.
    private func worded(_ own: ConnectionProblem) -> ConnectionProblem {
        own.under(tunnel: tunnelShows(), host: control.tunnelFact,
                  tailnetAddress: TailscaleApp.isTailnetAddress(config.url))
    }

    /// The tunnel's message came or went: an offline
    /// server says the tunnel's problem or its own again, at once. `ProblemGate` keeps the
    /// server's own problem all along, so nothing has to fail again first.
    func tunnelNoticeChanged() {
        guard case .offline(let shown) = phase, let own = gate.shown else { return }
        let p = worded(own)
        if p != shown { show(.offline(p)) }
    }

    private func show(_ p: Phase) {
        if p == .online || p == .idle {
            graceTask?.cancel()
            graceTask = nil
            pendingProblem = nil
            gate.reset()
            wake.connected()
            wakeTask?.cancel()
            wakeTask = nil
        }
        if waking { waking = false }
        if p != .online {
            synced = false
            statesWentStale()
            agentsWentStale()
        }
        if p.problem != nil, !recovering { recovering = true }
        if p == .idle, recovering { recovering = false }
        if phase != p { phase = p }
    }

    /// A drop from online shows only if it outlasts `phaseGrace`, so a blip that reconnects at once
    /// never reaches the screen.
    private func waitOutDrop() {
        guard graceTask == nil else { return }
        graceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.phaseGrace * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.graceTask = nil
            guard self.control.state != .connected, !self.wake.holds, let p = self.pendingProblem else { return }
            self.show(.offline(self.worded(self.gate.observe(p))))
        }
    }

    /// The server answered and turned the connection away (an HTTP status, or a refused port):
    /// waiting won't change that.
    private static func answered(_ f: ConnectionFailure) -> Bool {
        f.httpStatus != nil || f.posixCode == Int(ECONNREFUSED)
    }

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// The app went to the background: a drop from here on is held until the return.
    func enteredBackground() {
        // Nothing is retried in the background, and no wait for a retry stays armed.
        control.enteredBackground()
        wake.enteredBackground(online: phase == .online && control.state == .connected)
        // No events arrive while the app is suspended.
        agentsWentStale()
        returns += 1
        #if DEBUG
        // `-wakeTest drop|unreachable` (testing): lose the connection as the app goes, as iOS does.
        if let t = UserDefaults.standard.string(forKey: "wakeTest") {
            control.dropForTesting(unreachable: t == "unreachable")
        }
        #endif
    }

    /// The app is back: hold drops for `ForegroundWake.grace` while the connections are checked.
    private func beginWake() {
        guard wake.enteredForeground(now: Self.now(), expensive: network?.snapshot.expensive ?? false),
              let until = wake.deadline else { return }
        // A drop held while in the background shows now if it was a clear one.
        if let p = pendingProblem, ForegroundWake.isClear(p.kind, answered: false, network: network?.snapshot ?? .unknown) {
            endWake()
            return
        }
        if control.state != .connected, !waking { waking = true }
        wakeTask?.cancel()
        wakeTask = Task { [weak self] in
            let left = until - Self.now()
            if left > 0 { try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)) }
            guard !Task.isCancelled, let self else { return }
            self.wakeTask = nil
            if self.wake.expire(now: Self.now()) { self.endWake() }
        }
    }

    /// The hold is over: a drop that is still unresolved shows as any other does.
    private func endWake() {
        wakeTask?.cancel()
        wakeTask = nil
        guard control.state != .connected, let p = pendingProblem else { return }
        show(.offline(worded(gate.observe(p))))
    }

    func start() {
        #if DEBUG
        if simulated != nil { return }
        #endif
        guard !started else { control.kick(.foreground); return }
        guard control.hasValidAddress else {
            // A typo in Settings: say so, and don't retry an address that can't work.
            let f = ConnectionFailure.invalidAddress(config.url)
            show(.offline(gate.observe(ConnectionProblem.classify(f, network: .unknown))))
            lastError = f.message
            return
        }
        started = true
        // The path as it is now, so the deadlines fit Wi-Fi or cellular from the first attempt. One that isn't known
        // yet is told when it is (`pathStarted`).
        if network?.isKnown == true { tellPath(interfaceChanged: false) }
        LinkMarks.mark("connect")  // PERF
        // In this turn: at a launch the first layout of the window comes behind it, and takes long. Every welcome
        // starts a sync, and RexControl keeps retrying with backoff (`controlChanged`).
        control.startConnecting()
    }

    #if DEBUG
    /// `-dropTest <after>,<away>` (testing): that many seconds after the first sync the
    /// connection is dropped with the app in front, and stays down for `away` seconds
    /// (docs/debug-args.md).
    private func dropForTesting() {
        guard let arg = UserDefaults.standard.string(forKey: "dropTest") else { return }
        let parts = arg.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2 else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(parts[0] * 1_000_000_000))
            NSLog("DROP_TEST away %.0fs", parts[1])
            self?.control.loseHostForTesting(for: parts[1])
        }
    }
    #endif

    func stop() {
        control.disconnect()
        started = false
        show(.idle)
    }

    /// Back in the foreground: reconnect if needed (which resyncs), or resync the live connection,
    /// unless it proves that nothing was missed (`ReturnRead`). `suspended`: how long iOS had
    /// stopped the app while it was in the background, nil when that isn't known.
    /// From the background, the connection is also pinged (`RexControl.wake`): it may have died
    /// while the app was suspended, and a dead one is made again at once. Drops meanwhile are
    /// held (`beginWake`).
    func resume(fromBackground: Bool = false, suspended: Duration? = nil) {
        guard fromBackground, started else {
            start()
            guard control.state == .connected else { return }
            // A sync under way answers it as well: nothing was missed since that began.
            if syncing || returnRead(.front) == .keep {
                control.checkLiveness()
            } else {
                scheduleResync(after: 0)
            }
            return
        }
        #if DEBUG
        if simulated != nil { return }
        #endif
        beginWake()
        let wasConnected = control.state == .connected
        returns += 1
        let mine = returns
        control.wake()
        // One that drops resyncs when it is back.
        guard wasConnected else { return }
        // `awaitsVerdict`: the ping of the return is out, and its pong will be heard.
        guard control.awaitsVerdict, returnRead(.background(suspended: suspended, answered: false)) == .askConnection else {
            return scheduleResync(after: 0)
        }
        control.observeVerdict { [weak self] in
            guard let self, mine == self.returns else { return false }
            if self.returnRead(.background(suspended: suspended, answered: true)) == .keep {
                // An event just in still waits for its turn on screen (`flush`).
                self.applyPendingMeta()
                self.agentsWereRead()
                self.tellSynced()
            } else {
                self.scheduleResync(after: 0)
            }
            return false
        }
    }

    private func returnRead(_ away: ReturnRead.Away) -> ReturnRead.Verdict {
        // What a sync asks for again when it has no answer yet counts as failed.
        let missing = !unreadStates.isEmpty || capabilities.needsCreatorRead || !keymap.isCurrent || platform == nil || identity == nil
        // An event asked for a read that isn't in yet: a session or a pane may be missing.
        let reading = viewReads > 0 || !metaReads.isEmpty || droppedBlocksTask != nil || sessionListTask != nil
            || sessions.contains { e in
                guard let v = views[e.id] else { return true }
                return v.windows.contains { $0.allBlocks.contains { $0.isTerminal && currentMeta($0.id) == nil } }
            }
        return ReturnRead.verdict(connection: control.state == .connected ? connectionSerial : nil, wholeRead: wholeRead,
                                  incomplete: readFailed || missing || reading, away: away)
    }

    /// The server's state is known on a live connection: whoever waits for that hears it.
    private func tellSynced() {
        push?.serverReady(self)
        tellForward()
        treeBlocks?.serverSynced(self)
        setupSignals?(.ready)
    }

    /// The browser's forward ends on a server without tunnels. Not known yet is no such answer: while the creators'
    /// list is on its way it hears nothing.
    private func tellForward() {
        guard capabilities.creators == .unknown, let read = creatorsTask else { forward?.serverSynced(self); return }
        let serial = connectionSerial
        Task {
            await read.value
            if serial == connectionSerial, control.state == .connected { tellForward() }
        }
    }

    /// The phone's network changed: whatever failed may work now, so try at once.
    func networkChanged() {
        if let snap = network?.snapshot, wake.networkChanged(snap) {
            // No network: waking up can't finish, so say so now.
            if let p = pendingProblem {
                pendingProblem = ConnectionProblem(kind: .noInternet, detail: p.detail)
            }
            endWake()
        }
        gate.networkChanged()
        guard started else { return }
        // Not every report is a new route: with no path nothing is tried, and with one again a
        // wait that had stopped goes on. `routeChanged()` says when the route really changed.
        tellPath(interfaceChanged: false)
    }

    /// The path monitor's first report: the path the app started on, which `start()` may have
    /// been too early to read. No change, so nothing is asked.
    func pathStarted() {
        guard started else { return }
        tellPath(interfaceChanged: false)
    }

    /// The route really changed and has settled (`RouteWatch`): another kind of interface, other
    /// tunnel addresses, or a path after none. The connection decides by its policy: a socket
    /// that is up is pinged and never torn down, and a server that is down gets one attempt only
    /// past the floor.
    func routeChanged() {
        guard started else { return }
        tellPath(interfaceChanged: true)
    }

    /// Passes the phone's network path on to the control connection.
    private func tellPath(interfaceChanged: Bool) {
        let snap = network?.snapshot ?? .unknown
        control.pathChanged(satisfied: snap.reachable, expensive: snap.expensive, interfaceChanged: interfaceChanged)
    }

    /// The user moved to this server from another one: a tap. A server that is down gets one
    /// attempt now (none while one is under way); a connected one needs nothing. Moving between
    /// the tabs and panes of one server is not a tap and asks for nothing.
    func opened() {
        guard started, control.state != .connected else { return }
        control.kick(.user)
    }

    /// Try Again: retry now, with `retrying` set until the attempt ends. `asked` false for a pull to
    /// refresh, which doesn't offer a refused sign-in again.
    func retryNow(asked: Bool = true) {
        wanted?()
        guard phase != .online else { return }
        retrying = true
        retryStarted = Date()
        retryEnd?.cancel()
        #if DEBUG
        if simulated != nil {
            retryEnd = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                guard !Task.isCancelled else { return }
                self?.retrying = false
            }
            return
        }
        #endif
        guard started else { return start() }
        if asked { control.tryAgain() } else { control.kick(.user) }
    }

    /// Reconnect from the sidebar: a fresh connection when online, else a retry that keeps the
    /// offline screen steady.
    func reconnect() {
        wanted?()
        if control.state == .connected {
            stop()
            start()
        } else {
            retryNow()
        }
    }

    private func endRetry() {
        guard retrying else { return }
        let left = Self.minRetryShow - Date().timeIntervalSince(retryStarted)
        retryEnd?.cancel()
        retryEnd = Task { [weak self] in
            if left > 0 { try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            self?.retrying = false
        }
    }

    #if DEBUG
    /// `-simulateOffline <kind>`: show that problem and never connect.
    func simulate(_ kind: ConnectionProblem.Kind) {
        simulated = kind
        show(.offline(ConnectionProblem(kind: kind, detail: "Simulated: -simulateOffline \(kind.rawValue)")))
    }
    #endif

    /// Pull to refresh: reload everything when online. A server that is down is tried again
    /// only when `retry` says so: a pull tries one server that is down, not all of them
    /// (`AppModel.refresh`).
    func refresh(retry: Bool = true) async {
        if retry { wanted?() }
        if control.state == .connected {
            readNow()
            await bootstrap()
            // Also over the new client that a refused one is left for.
            readNow()
        } else {
            if retry { retryNow(asked: false) }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
    }

    // MARK: Full sync

    func scheduleResync(after delay: Double = 0.25) {
        wholeRead = nil
        agentsWentStale()
        // The one under way is followed by another.
        if syncing { syncAgain = true; return }
        resyncTask?.cancel()
        resyncTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, let self, self.maySync else { return }
            self.resyncTask = nil
            await self.bootstrap()
        }
    }

    /// The pickers' states wait for the first full read on the next connection, which fills
    /// `unreadStates` again with the panes it can't read.
    private func statesWentStale() {
        knownMeta = [:]
        takenReads = [:]
        frontDoubts.missedAny()
        if statesLoaded { statesLoaded = false }
        if !unreadStates.isEmpty { unreadStates = [] }
        statusesKnown.removeAll()
        // Reads under way belong to the old connection: none of them counts now.
        statusRereads.removeAll()
    }

    /// A status read of the pane answered and was applied: every record is known. It leaves
    /// `unreadStates` when `agentKeys` is next brought up to date.
    func statusesApplied(_ bid: String) {
        guard unreadStates.contains(bid) else { return }
        statusesKnown.insert(bid)
        agentsMayHaveChanged()
    }

    /// A read of the pane's statuses failed. Counts only in the first full read after a connect,
    /// and asks for nothing more.
    func statusesNotApplied(_ bid: String) {
        guard !statesLoaded else { return }
        statusesKnown.remove(bid)
        if !unreadStates.contains(bid) { unreadStates.insert(bid) }
    }

    /// Reads a pane of `unreadStates` again, statuses only: asked by a status event for it. At
    /// most one is under way per pane: an event meanwhile keeps the `records` it names, and the
    /// answer gives the others. A failure, or a connection that changed, ends it: the pane stays
    /// unread until an event or a sync asks again. On cellular it waits its turn behind the
    /// sync's reads (`syncCalls`).
    ///
    /// `isNew`: a new pane whose first status read failed, asked once more though it isn't one of
    /// `unreadStates`.
    func rereadStatuses(_ sid: String, _ bid: String, records: Set<String> = [], isNew: Bool = false) {
        if statusRereads[bid] != nil {
            statusRereads[bid]?.records.formUnion(records)
            return
        }
        guard isNew || unreadStates.contains(bid), control.state == .connected else { return }
        nextMetaRead += 1
        let reread = StatusReread(serial: connectionSerial, read: nextMetaRead, doubts: frontDoubts.count)
        statusRereads[bid] = reread
        let gated = gatesSync
        Task { [weak self] in
            guard let self else { return }
            let sent: BlockMeta?? = if gated {
                await self.syncCalls.run { await self.sendReread(sid, bid, reread) }
            } else {
                await self.sendReread(sid, bid, reread)
            }
            self.finishReread(sid, bid, reread, sent)
        }
    }

    /// Whether the read is still the pane's own, on this connection.
    private func isCurrent(_ reread: StatusReread, _ bid: String) -> Bool {
        reread.serial == connectionSerial && statusRereads[bid]?.read == reread.read
    }

    /// The read's answer: nil when it wasn't sent (its connection or its turn is gone), `.some(nil)`
    /// when it failed.
    private func sendReread(_ sid: String, _ bid: String, _ reread: StatusReread) async -> BlockMeta?? {
        guard isCurrent(reread, bid), control.state == .connected else { return nil }
        return .some(await readStatuses(sid, bid, creator: blockInfo(session: sid, block: bid)?.creator ?? ""))
    }

    private func finishReread(_ sid: String, _ bid: String, _ reread: StatusReread, _ sent: BlockMeta??) {
        // From an earlier connection, or no longer the pane's: nothing of it counts and nothing
        // follows it.
        guard isCurrent(reread, bid) else { return }
        let heard = statusRereads.removeValue(forKey: bid)?.records ?? []
        // Not sent, or failed: the pane stays unread, and nothing is tried again.
        guard case .some(let answer?) = sent, reread.read > takenReads[bid]?.statuses ?? 0 else { return }
        // Something was missed while it was out: the answer may be older than that.
        if frontDoubts.mayPredate(bid, askedAt: reread.doubts) {
            rereadStatuses(sid, bid)
            return
        }
        applyStatuses(bid, answer, heard: heard, read: reread.read)
    }

    /// Applies a pane's statuses by themselves, as read `read` gave them.
    private func applyStatuses(_ bid: String, _ answer: BlockMeta, heard: Set<String>, read: Int) {
        var cur = pendingMeta[bid] ?? meta[bid] ?? BlockMeta()
        applyRead(answer.statuses, heard: heard, to: &cur, bid)
        takenReads[bid, default: (0, 0)].statuses = read
        pendingMeta[bid] = nil
        statusShownAt[bid] = Date()
        meta[bid] = cur
        knownMeta[bid, default: []].insert(.statuses)
        statusesApplied(bid)
    }

    /// Takes the panes known again out of `unreadStates`, right after `agentKeys` was updated.
    /// True when there were any.
    @discardableResult
    private func applyStatusesKnown() -> Bool {
        guard !statusesKnown.isEmpty else { return false }
        let next = unreadStates.subtracting(statusesKnown)
        statusesKnown = []
        guard next != unreadStates else { return false }
        unreadStates = next
        return true
    }

    /// The agent states may be out of date until the next full read ends.
    func agentsWentStale() {
        agentsStale += 1
        agentsCurrent = false
        frontDoubts.missedAny()
        for id in reports.ids { reports.set(id, AgentReport(metaBoxes[id]?.value, run: run(id))) }
    }

    /// Every agent's state has been read. `agentKeys` is brought up to date now, not a turn
    /// later, so whoever sees `agentsCurrent` can read it at once instead of walking the tabs.
    func agentsWereRead() {
        let keys = currentAgentKeys()
        if keys != agentKeys { agentKeys = keys }
        applyStatusesKnown()
        agentsCurrent = true
        if !statesLoaded { statesLoaded = true }
        agentsKnown?()
    }

    /// The most sessions a sync names in `session.bootstrap`, so that its answer, which holds a view of
    /// each, stays well inside the 1 MiB a message may have. The rest are attached one by one.
    static let namedSessions = 32

    /// The sessions this computer had when last seen, for `session.bootstrap` to attach and answer with
    /// their views: those on screen first. The server skips what it doesn't know, and refuses the
    /// whole call for something that is no session id.
    private func sessionsToName() -> [String] {
        guard !namesNone else { return [] }
        let hidden = hiddenSessions()
        var seen = Set<String>()
        let onScreen = [shownSession?()].compactMap { $0 } + (shownTabs?() ?? []).map { $0.session }
        let known = sessions.isEmpty ? savedSessions?() ?? [] : orderedSessions.map(\.id)
        return Array((onScreen + known).filter { $0.hasPrefix("session:") && !hidden.contains($0) && seen.insert($0).inserted }
            .prefix(Self.namedSessions))
    }

    /// A sync whose first call has left, and how things were then.
    private struct Sync {
        var bootstrap: RexControl.SentCall
        /// The call named sessions to attach.
        var named: Bool
        var connection: Int
        var stale: Int
        var change: Int
        /// Bars reported from here on are as new as anything this sync reads.
        var progressMark = ContinuousClock.now
        /// Its mark in `sessionNews`.
        var asked: Int
    }

    // One full read is under way at a time (`syncing`): its first call, the attaches, the sessions and tabs, on a slow
    // link the wait for the panes' screens, then the other reads. `finish` alone ends it. One asked for meanwhile
    // (`syncAgain`) takes its place at the next step (`goesOn`), as a lost connection and the background end it there.

    /// Reads the whole server state and replaces the local copy with it.
    func bootstrap() async {
        if syncing { syncAgain = true } else if control.refusal != nil { control.startOver() } else { await finish(beginSync()) }
    }

    /// Sends a sync's first call, in this turn.
    private func beginSync() -> Sync {
        syncing = true
        syncAgain = false
        // One that is due would read the same again.
        resyncTask?.cancel()
        resyncTask = nil
        panesForSync = nil
        portsHeld = false
        touchedBlocks = []
        touchedSessions = []
        wholeRead = nil
        readFailed = false
        // A session list read that began before this sync is older than it.
        sessionListGeneration += 1
        listIsNewer = false
        let named = sessionsToName()
        return Sync(bootstrap: control.callNow("session.bootstrap", ["event_scope": "all", "attach_session_ids": named]),
                    named: !named.isEmpty, connection: connectionSerial, stale: agentsStale, change: layoutChange,
                    asked: sessionNews.ask())
    }

    private func finish(_ sync: Sync) async {
        let connection = sync.connection, stale = sync.stale
        var asked: Int? = sync.asked
        /// What the sync says of the sessions is taken, or never will be.
        func sessionsSettled() {
            if let mark = asked { sessionNews.answered(mark) }
            asked = nil
        }
        defer {
            sessionsSettled()
            // A later connection has a sync of its own.
            if connection == connectionSerial {
                syncing = false
                panesForSync = nil
                portsHeld = false
                if syncAgain { syncAgain = false; scheduleResync(after: 0.1) }
            }
        }
        do {
            let r = try await control.answer(to: sync.bootstrap)
            LinkMarks.mark("bootstrap")  // PERF
            if let st = r.obj("server_status"), let ts = st.obj("tailscale") {
                hostName = ts.str("dns_name")
            }
            // Another system may run at this address now (a computer with two).
            if let old = capabilities.hostID, old != r.obj("server_status")?.str("host_id") { platform = nil }
            capabilities.status(instance: r.obj("server_status")?.str("instance_id"),
                                hostID: r.obj("server_status")?.str("host_id"))
            // Asked once: on a slow link nothing the pane on screen doesn't need stands in front of
            // its ticket and its first screen, and what does goes in the order it is missed.
            let slow = control.linkIsSlow && !isSample
            portsHeld = slow
            panesForSync = []
            // Once per server process and revision, not on every sync: the list is about 70 KB.
            // Not awaited: what the sync shows doesn't wait for a list only entry points read.
            let readsCreators = capabilities.needsCreatorRead
            if readsCreators, !slow, goesOn(sync) { loadCreators { self.goesOn(sync) } }
            #if DEBUG
            // One line per sync, to count syncs and creator reads on a device or simulator.
            NSLog("CONTROL_SYNC creators=%@", readsCreators ? "read" : "kept")
            #endif
            let hidden = hiddenSessions()
            let list = (r.obj("attach_all")?.arr("sessions") ?? []).map {
                SessionEntry(id: $0.str("session_id") ?? "", label: $0.str("label") ?? "")
            }.filter { !hidden.contains($0.id) }
            var fresh: [String: SessionView] = [:]
            for v in r.arr("attached_sessions").compactMap({ $0.obj("view") }).map(SessionView.init) where !hidden.contains(v.sessionID) {
                fresh[v.sessionID] = v
                attachedOn[v.sessionID] = connection
            }
            // What the answer lacks is attached now: a session this app didn't know, or every one of a
            // server that knows no names. The session on screen first. On a slow link at the gate; on
            // a fast one all at once.
            let shown = shownSession?()
            let ids = Self.shownFirst(list.map(\.id).filter { fresh[$0] == nil }, shown: shown) { $0 }
            let read = ViewReads()
            let attachOne: @MainActor (String) async -> Void = { [weak self] id in
                guard let self, self.goesOn(sync) else { return }
                read.asked += 1
                if let v = await self.fetchView(id) { read.views[v.sessionID] = v }
            }
            if gatesSync {
                await syncCalls.each(ids, attachOne)
            } else {
                await withTaskGroup(of: Void.self) { g in
                    for id in ids { g.addTask { await attachOne(id) } }
                }
            }
            fresh.merge(read.views) { $1 }
            // The connection was lost under the reads, or not all of them left: what they lack says nothing
            // about the server. The last screen stays, and the sync that follows replaces it.
            guard connection == connectionSerial, control.state == .connected, read.asked == ids.count else { return }
            // Replace, don't merge. Sessions changed by events during the sync get one more read.
            // What reads the same is not set again: every reader of it would draw again.
            // What was heard meanwhile is newer than what the sync read.
            let hiddenNow = hiddenSessions()
            fresh = sessionNews.views(fresh, since: sync.asked)
            let entries = sessionNews.sessions(listIsNewer ? sessions : list, now: sessions, since: sync.asked).filter { !hiddenNow.contains($0.id) }
                .map { e in SessionEntry(id: e.id, label: fresh[e.id]?.label ?? e.label) }
            let there = Set(entries.map(\.id))
            fresh = fresh.filter { there.contains($0.key) }
            // A view alone, which an event may have asked for, is no attach: its panes could show nothing.
            if list.contains(where: { there.contains($0.id) && (fresh[$0.id] == nil || attachedOn[$0.id] != connection) }) { readFailed = true }
            for s in sessions where !there.contains(s.id) { sessionNews.noteWent(s.id) }
            if entries != sessions { sessions = entries } else { sessionsConfirmed() }
            let next = held(fresh, server: Set(fresh.keys))
            if next != views { views = next } else { viewsConfirmed() }
            sessionsSettled()
            layoutChanges = layoutChanges.filter { $0.value > sync.change }
            let live = Set(fresh.values.flatMap { $0.windows.flatMap(\.allBlocks).map(\.id) })
            paneNames.removeAll { !live.contains($0) }
            forgetGonePanes()
            // One whose session couldn't be read may have changed.
            knownMeta = knownMeta.filter { live.contains($0.key) }
            takenReads = takenReads.filter { live.contains($0.key) }
            if !unreadStates.isSubset(of: live) { unreadStates.formIntersection(live) }
            // A sync means events may have been missed, a bar's removal among them: bars with
            // no report since the sync began go. A bar reported during the sync is live and stays.
            clearProgressBoxes(notSeenSince: sync.progressMark)
            listed = true
            // Sessions and tabs are in: the app can show them while metadata loads.
            if !synced, control.state == .connected {
                synced = true
                LinkMarks.mark("tabs")  // PERF
                firstSynced?()
                recovering = false
            }
            guard goesOn(sync) else { return }
            portsSynced()
            for sid in touchedSessions where there.contains(sid) { refreshView(sid) }
            if slow {
                guard await firstScreens(sync) else { return }
            }
            // As they are now: of the panes that closed or came meanwhile too.
            let blocks: [(session: String, block: String)] = views.values.flatMap { v in
                v.windows.flatMap(\.allBlocks).filter(drawsAsTerminal).map { (v.sessionID, $0.id) }
            }
            let came = panesForSync ?? []
            panesForSync = nil
            var rest = Self.shownFirst(blocks, shown: shownSession?()) { $0.session }, failed: Set<String> = []
            if slow, loadsAhead?() == true, let open = shownSession?() {
                // These tell which tab of the open session is likely to be opened next.
                failed = await loadMeta(rest.filter { $0.session == open }, while: { self.goesOn(sync) })
                guard await tabsAhead(sync) else { return }
                rest.removeAll { $0.session == open || views[$0.session]?.windowContaining(block: $0.block) == nil }
            }
            failed.formUnion(await loadMeta(rest, while: { self.goesOn(sync) }))
            guard goesOn(sync) else { return }
            askNewAgain(blocks.filter { came.contains($0.block) }, failed: failed)
            if stale == agentsStale { agentsWereRead() }
            if slow {
                portsHeld = false
                // The ports follow the creators' list where it has to be read.
                if capabilities.needsCreatorRead, creatorsTask == nil { loadCreators { self.goesOn(sync) } } else { fillAllPorts() }
                async let hostsRead: Void = loadHosts()
                async let platformRead: Void = loadPlatform()
                await loadIdentity(r)
                _ = await (hostsRead, platformRead)
            } else {
                await loadHosts()
                guard goesOn(sync) else { return }
                await loadPlatform()
                guard goesOn(sync) else { return }
                await loadIdentity(r)
            }
            guard goesOn(sync) else { return }
            let status = r.obj("server_status")
            await keymap.load(ifNot: status?.str("instance_id"), hash: status?.obj("config")?.str("hash"))
            guard goesOn(sync) else { return }
            LinkMarks.mark("metadata")  // PERF
            lastError = nil
            // `stale`: the app may have left, or a gap shown, while this was read.
            if stale == agentsStale { wholeRead = connection }
            tellSynced()
        } catch {
            // Part of a refused call may have taken effect: no later sync is made for this client. One that shows
            // something keeps it until then. Another is made at once, and after a new client's refusal it names
            // nothing. A new client that is refused that as well can't be used: it waits for Try Again.
            if connection == connectionSerial, control.state == .connected, let refused = error as? RexError, refused.code != "client" {
                control.refusal = refused
                if !listed {
                    let isNew = !control.continuesClient
                    if isNew, sync.named { namesNone = true }
                    return control.startOver(final: isNew && !sync.named)
                }
            }
            lastError = error.localizedDescription
            // Connected but the server refused the sync: show the app with what it has rather than
            // holding the "back in range" card forever.
            if control.state == .connected { recovering = false }
        }
    }

    private func fetchView(_ sessionID: String) async -> SessionView? { try? await readView(sessionID, attaching: true) }

    /// One session's view as the server has it, attaching the session if asked to. A session that went after
    /// this was asked is gone, whatever the answer says.
    func readView(_ sid: String, attaching: Bool = false) async throws -> SessionView {
        let serial = connectionSerial, asked = sessionNews.ask()
        defer { sessionNews.answered(asked) }
        let r = try await control.call(attaching ? "session.attach" : "session.view", ["session_id": sid])
        guard !sessionNews.hasGone(sid, since: asked) else { throw RexError(code: "not_found", message: "the session closed", status: 404) }
        guard let v = r.obj("view") ?? (attaching ? nil : r) else { throw RexError.local("no view in the answer") }
        if attaching { attachedOn[sid] = serial }
        return SessionView(v)
    }

    /// The server says its creators changed, from revision 43 with two events at once
    /// (`creator_changed` to a session, `block_creators_changed` to everyone): one read for both.
    func creatorsChanged() {
        guard !creatorsDue else { return }
        creatorsDue = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard let self else { return }
            self.creatorsDue = false
            self.loadCreators()
        }
    }

    /// Reads `block_creator.list` into `capabilities`: on the first sync with a server process at
    /// a revision, and when the server says the creators or the hosts changed. Of a burst of
    /// calls only the newest one's answer is used. `goesOn`: whether it may still leave once its turn comes.
    func loadCreators(while goesOn: @escaping @MainActor () -> Bool = { true }) {
        let serial = connectionSerial
        creatorsRead += 1
        let read = creatorsRead
        creatorsTask = Task { [weak self] in
            guard let self else { return }
            // Outer nil: it never left.
            let ask: @MainActor () async -> JSONObject?? = {
                guard serial == self.connectionSerial, goesOn() else { return nil }
                return .some(try? await self.control.call("block_creator.list"))
            }
            let answer = self.gatesSync ? await self.syncCalls.run { await ask() } : await ask()
            guard read == self.creatorsRead else { return }
            self.creatorsTask = nil
            // A read that never left, or that the connection dropped under, says nothing about the
            // server: what is known stays, and the next sync asks again.
            guard let r = answer, serial == self.connectionSerial, self.control.state == .connected else {
                self.capabilities.creatorReadLost()
                return
            }
            self.capabilities.creatorsLoaded(r, serial: serial)
            LinkMarks.mark("creators")  // PERF
            if let catalog = self.capabilities.catalog { self.keymap.know(catalog) }
            // The panes' ports are read once the server is known to list them.
            self.refreshPortRows()
            self.fillAllPorts()
        }
    }

    private func loadPlatform() async {
        if platform == nil, let v = try? await control.call("server.version") { platform = v.str("platform") }
    }

    private func loadIdentity(_ bootstrap: JSONObject) async {
        guard identity == nil, let who = try? await control.call("server.whoami") else { return }
        identity = ServerIdentity(status: bootstrap.obj("server_status"), version: nil, whoami: who, sessions: nil, clients: nil)
    }

    func loadHosts() async {
        if let r = try? await control.call("hosts.list") {
            hosts = r.arr("hosts").map { HostEntry(id: $0.str("id") ?? "", label: $0.str("label") ?? "host",
                                                   endpoints: ($0["endpoints"] as? [String]) ?? []) }
        } else {
            readFailed = true
        }
    }

    /// Drops sessions that became hidden after they were listed: the server announces a new
    /// session before the call that made it returns.
    func dropHiddenSessions() {
        let hidden = hiddenSessions()
        guard sessions.contains(where: { hidden.contains($0.id) }) || views.keys.contains(where: hidden.contains) else { return }
        sessions.removeAll { hidden.contains($0.id) }
        for id in hidden { views[id] = nil }
    }

    /// Attaches one new session (for `session_created`).
    func attach(_ sessionID: String) async {
        guard !hiddenSessions().contains(sessionID) else { return }
        guard let v = await fetchView(sessionID) else { return viewNotRead(sessionID) }
        apply(view: v)
        await loadNewMeta(v.windows.flatMap(\.allBlocks).filter(drawsAsTerminal).map { (sessionID, $0.id) })
    }

    func apply(view: SessionView) {
        guard !hiddenSessions().contains(view.sessionID) else { return }
        sessionNews.noteRead(view)
        let old = views[view.sessionID]
        if let old, old.revision > view.revision { return }
        if transfers.isEmpty, leaving.isEmpty, shownTabs?().contains(where: { $0.session == view.sessionID }) != true {
            views[view.sessionID] = view
        } else {
            // A tab on its way to another session is in exactly one of them at every moment.
            var next = views
            next[view.sessionID] = view
            views = held(next, server: [view.sessionID])
        }
        createdBlocksShown(view)
        if let i = sessions.firstIndex(where: { $0.id == view.sessionID }) {
            if sessions[i].label != view.label { sessions[i].label = view.label }
        } else {
            sessionCame(view.sessionID, label: view.label)
        }
    }

    /// A session was made: it is listed at once.
    func sessionCame(_ id: String, label: String) {
        sessionNews.noteCame(id)
        if !sessions.contains(where: { $0.id == id }) { sessions.append(SessionEntry(id: id, label: label)) }
    }

    func sessionWent(_ id: String) {
        sessionNews.noteWent(id)
        sessions.removeAll { $0.id == id }
        if views[id] != nil { views[id] = nil }
    }

    /// A session this app asked for at `mark` was made. False when it closed before the answer came.
    @discardableResult
    func sessionMade(_ id: String, label: String, since mark: Int) -> Bool {
        guard !sessionNews.hasGone(id, since: mark) else { return false }
        sessionCame(id, label: label)
        return true
    }

    /// What shows of a session may be old. Not of one that is gone: there is nothing left to read.
    private func viewNotRead(_ id: String) {
        if sessions.contains(where: { $0.id == id }) { readFailed = true } else { layoutChanges[id] = nil }
    }

    /// Whether the panes of a session are where its view says, as far as the server has told.
    func layoutKnown(_ sessionID: String) -> Bool {
        agentsCurrent && layoutChanges[sessionID] == nil
    }

    /// Re-reads a session's layout from the server. Bursts of calls collapse into one read.
    func refreshView(_ sessionID: String) {
        layoutChange += 1
        layoutChanges[sessionID] = layoutChange
        guard !refreshScheduled.contains(sessionID) else { return }
        refreshScheduled.insert(sessionID)
        viewReads += 1
        Task {
            defer { viewReads -= 1 }
            try? await Task.sleep(nanoseconds: 80_000_000)
            refreshScheduled.remove(sessionID)
            let change = layoutChanges[sessionID]
            if let v = try? await readView(sessionID) {
                apply(view: v)
                // Unless it changed again while this was read.
                if layoutChanges[sessionID] == change { layoutChanges[sessionID] = nil }
            } else {
                viewNotRead(sessionID)
            }
        }
    }

    /// Every record of a pane, as just read. The records in `heard` are the events', which came
    /// while the read was out: they stay as they are held, or gone.
    private func applyRead(_ statuses: [String: ProgramStatus], heard: Set<String>, to m: inout BlockMeta, _ bid: String) {
        let before = m
        m.statuses = statuses.filter { !heard.contains($0.key) }
            .merging(before.statuses.filter { heard.contains($0.key) }) { _, held in held }
        statusesChanged(bid, from: before, to: m)
    }

    /// A pane's records were heard or read.
    func statusesChanged(_ bid: String, from before: BlockMeta, to m: BlockMeta) {
        statusNews[bid, default: 0] += 1
        paneNews?(self, bid, m)
        if before.statuses.mapValues(\.state) != m.statuses.mapValues(\.state) { stateChanged(bid) }
        let top = GlanceSource.current(m)
        if top?.state == ActionGuard.waiting, top != GlanceSource.current(before) { waitReported?() }
    }

    private func readStatuses(_ sid: String, _ bid: String, creator: String) async -> BlockMeta? {
        // Only the terminal creator's panes run programs: the others are asked for their title.
        guard BlockCall.isShell(creator: creator) else { return BlockMeta() }
        guard let r = try? await control.blockCall("com.superlogical.terminal.program_status", session: sid, block: bid) else { return nil }
        var m = BlockMeta()
        for rec in r.arr("records") { m.statuses[rec.str("id") ?? ""] = ProgramStatus(rec) }
        return m
    }

    private func readTitle(_ sid: String, _ bid: String, creator: String) async -> String?? {
        do {
            return .some(try await control.blockCall("com.superlogical.terminal.title", session: sid, block: bid, creator: creator).str("title"))
        } catch {
            // A pane whose creator has no such method has no title to miss: reading again won't help.
            if (error as? RexError)?.code != "method_not_found" { readFailed = true }
            return nil
        }
    }

    func readProcess(_ sid: String, _ bid: String, creator: String) async -> (name: String?, pid: Int?, exited: Bool)? {
        guard BlockCall.isShell(creator: creator) else { return (nil, nil, false) }
        guard let r = try? await control.blockCall("com.superlogical.terminal.process", session: sid, block: bid) else { return nil }
        let fg = r.obj("foreground")
        // Null while the program runs.
        return (fg.map(ProcessNames.label), fg?.int("pid"), r.obj("last_exit") != nil)
    }

    /// One of a block's three reads.
    private struct MetaRead: Sendable {
        enum Part: Sendable { case statuses, title, process }
        var session: String
        var block: String
        var part: Part
    }

    /// A block's answers as they come. Outer nil: the call failed, keep what we had. Inner nil:
    /// the server has none.
    private struct MetaAnswer {
        var statuses: BlockMeta?
        var title: String??
        var process: (name: String?, pid: Int?, exited: Bool)?
        var left = 3
    }

    /// The answers of one `loadMeta`, by block, until each block has its three, and the blocks
    /// whose statuses couldn't be read.
    @MainActor private final class MetaAnswers {
        var blocks: [String: MetaAnswer] = [:]
        var failed: Set<String> = []
    }

    /// The views of one sync, as they are read.
    @MainActor private final class ViewReads {
        var views: [String: SessionView] = [:]
        /// How many sessions were asked for.
        var asked = 0
    }

    /// The creators of the blocks that aren't shells, by block: found once for a whole read, since
    /// looking a block up goes through its session's tabs.
    private func otherCreators(_ blocks: [(session: String, block: String)]) -> [String: String] {
        var found: [String: String] = [:]
        for sid in Set(blocks.map(\.session)) {
            for w in views[sid]?.windows ?? [] {
                for b in w.allBlocks where !b.isShell { found[b.id] = b.creator }
            }
        }
        return found
    }

    /// `loadMeta` for new panes. One whose statuses couldn't be read, though its program is known,
    /// is asked for them once more: nothing else would until the next full read.
    func loadNewMeta(_ blocks: [(session: String, block: String)]) async {
        guard panesForSync == nil else {
            panesForSync?.formUnion(blocks.map(\.block))
            return
        }
        askNewAgain(blocks, failed: await loadMeta(blocks))
    }

    private func askNewAgain(_ blocks: [(session: String, block: String)], failed: Set<String>) {
        for b in blocks where failed.contains(b.block) && knownMeta[b.block]?.contains(.foreground) == true && !metaKnown(b.block) {
            rereadStatuses(b.session, b.block, isNew: true)
        }
    }

    /// Reads status, title and process for the blocks, in their order, and replaces what we had
    /// for them: three calls for each block, each block applied when its three have answered.
    /// On a fast link every call goes out in one turn; on a slow one they take turns at the gate
    /// (`syncCalls`): all three of the panes on screen, then every other pane's statuses, each
    /// applied when it is in, then the rest. What a live event changed while the read was out is newer than the read's
    /// answer and is kept. Of the statuses that is the records the events named: with the answer's
    /// others every record is known, however often the status changes, and nothing is read again.
    /// Returns the blocks whose statuses couldn't be read. `goesOn` is asked as each call's turn at the gate
    /// comes: a pane whose calls didn't all leave stays as it was.
    @discardableResult
    func loadMeta(_ blocks: [(session: String, block: String)], while goesOn: @escaping @MainActor () -> Bool = { true }) async -> Set<String> {
        nextMetaRead += 1
        let read = nextMetaRead
        // Asked now: `applyMeta` tells an answer older than what was missed since.
        metaReads[read] = Dictionary(blocks.map { ($0.block, MetaHeard()) }, uniquingKeysWith: { a, _ in a })
        let doubts = frontDoubts.count
        defer { metaReads[read] = nil }
        let creators = otherCreators(blocks)
        let serial = connectionSerial
        let answers = MetaAnswers()
        @MainActor func apply(_ sid: String, _ bid: String, _ a: MetaAnswer) {
            // Of a connection that is gone, or older than one that was taken: nothing of it counts.
            guard serial == connectionSerial, control.state == .connected, read > takenReads[bid]?.rest ?? 0 else { return }
            if a.statuses == nil { answers.failed.insert(bid) }
            applyMeta(sid, bid, a, read: read, doubts: doubts, isShell: creators[bid] == nil)
        }
        guard gatesSync else {
            await withTaskGroup(of: (String, String, MetaAnswer).self) { g in
                for (sid, bid) in blocks {
                    let creator = creators[bid] ?? ""
                    g.addTask {
                        async let st = self.readStatuses(sid, bid, creator: creator)
                        async let ti = self.readTitle(sid, bid, creator: creator)
                        async let pr = self.readProcess(sid, bid, creator: creator)
                        return (sid, bid, MetaAnswer(statuses: await st, title: await ti, process: await pr, left: 0))
                    }
                }
                for await (sid, bid, answer) in g { apply(sid, bid, answer) }
            }
            return answers.failed
        }
        let front = blocks.filter { portWatch[$0.block] != nil }, others = blocks.filter { portWatch[$0.block] == nil }
        @MainActor func parts(_ blocks: [(session: String, block: String)], _ parts: [MetaRead.Part]) -> [MetaRead] {
            blocks.flatMap { b in parts.map { MetaRead(session: b.session, block: b.block, part: $0) } }
        }
        let reads = parts(front, [.statuses, .title, .process]) + parts(others, [.statuses]) + parts(others, [.title, .process])
        await syncCalls.each(reads) { [weak self] r in
            // A read whose turn comes after its connection is gone is not sent on the next one, and the
            // reads of that connection's own sync don't wait behind it.
            guard let self, serial == self.connectionSerial, self.control.state == .connected, goesOn() else { return }
            var a = MetaAnswer()
            let creator = creators[r.block] ?? ""
            switch r.part {
            case .statuses: a.statuses = await self.readStatuses(r.session, r.block, creator: creator)
            case .title: a.title = await self.readTitle(r.session, r.block, creator: creator)
            case .process: a.process = await self.readProcess(r.session, r.block, creator: creator)
            }
            // The block's other reads may have answered meanwhile: only this part is taken.
            var now = answers.blocks[r.block] ?? MetaAnswer()
            switch r.part {
            case .statuses: now.statuses = a.statuses
            case .title: now.title = a.title
            case .process: now.process = a.process
            }
            now.left -= 1
            answers.blocks[r.block] = now
            if r.part == .statuses, now.left > 0, let answer = a.statuses, creators[r.block] == nil,
               serial == self.connectionSerial, self.control.state == .connected, read > self.takenReads[r.block]?.statuses ?? 0,
               !self.frontDoubts.mayPredate(r.block, askedAt: doubts), !(self.statesLoaded && self.pendingMeta[r.block] != nil) {
                self.applyStatuses(r.block, answer, heard: self.metaReads[read]?[r.block]?.records ?? [], read: read)
            }
            guard now.left == 0 else { return }
            answers.blocks[r.block] = nil
            apply(r.session, r.block, now)
        }
        return answers.failed
    }

    private func applyMeta(_ sid: String, _ bid: String, _ a: MetaAnswer, read: Int, doubts: Int, isShell: Bool) {
        if a.statuses == nil || a.process == nil { readFailed = true }
        let heard = metaReads[read]?[bid] ?? MetaHeard(), live = heard.fields
        var cur = pendingMeta[bid] ?? meta[bid] ?? BlockMeta()
        if let title = a.title, !live.contains(.title) { cur.title = title }
        cur.isShell = isShell
        if let fg = a.process, !live.contains(.foreground) {
            cur.foreground = fg.name
            cur.foregroundPID = fg.pid
        }
        // It exited while no connection was there to say so (`child_exited`).
        if a.process?.exited == true { cur.exited = true }
        takenReads[bid, default: (0, 0)].rest = read
        // A newer read of the statuses alone may have been taken: those stay.
        let newest = read > takenReads[bid]?.statuses ?? 0
        if newest, let answer = a.statuses {
            applyRead(answer.statuses, heard: heard.records, to: &cur, bid)
            takenReads[bid]?.statuses = read
        }
        var known: MetaFields = a.process != nil || live.contains(.foreground) ? .foreground : []
        if newest ? a.statuses != nil : knownMeta[bid]?.contains(.statuses) == true { known.insert(.statuses) }
        // Asked before something was missed, it may be older than that.
        knownMeta[bid] = frontDoubts.mayPredate(bid, askedAt: doubts) ? nil : known
        if statesLoaded, touchedBlocks.contains(bid), pendingMeta[bid] != nil {
            // An event during the sync: what it left on its way to the screen stays on its way
            // (`flush`). Not in the first full read after a connect: the screen would go on
            // showing the state from before it.
            pendingMeta[bid] = cur
        } else {
            pendingMeta[bid] = nil
            statusShownAt[bid] = Date()
            meta[bid] = cur
        }
        guard newest else { return }
        if a.statuses != nil { statusesApplied(bid) } else { statusesNotApplied(bid) }
    }

    // MARK: Actions
    //
    // Each action asks the server, then re-reads the server's view of the session. Nothing guesses a
    // layout locally. A failure shows a short notice and the view is re-read, so the screen matches
    // the server either way.

    @discardableResult
    func act(_ what: String, session sid: String?, _ body: () async throws -> JSONObject) async -> JSONObject? {
        do {
            let r = try await body()
            if let sid { refreshView(sid) }
            return r
        } catch {
            Notice.shared.show(Messages.couldNot(what, error, computer: config.name))
            if let sid { refreshView(sid) }
            return nil
        }
    }

    /// Why a call failed, in words (`Messages.reason`): never the server's own text.
    func reason(_ error: Error) -> String { Messages.reason(error, computer: config.name) }

    @discardableResult
    func createSession(label: String?) async -> String? {
        wanted?()
        var p: JSONObject = ["initial_windows": [["layout": ["block": ["flavor": "com.superlogical.terminal.shell"]]]]]
        if let label, !label.isEmpty { p["label"] = label }
        let asked = sessionNews.ask()
        let id = await act("create the session", session: nil, { try await self.control.call("session.create", p) })?.str("session_id")
        let isThere = id.map { sessionMade($0, label: label ?? "", since: asked) } ?? false
        sessionNews.answered(asked)
        guard let id, isThere else { return nil }
        await attach(id)
        return id
    }

    /// The new tab starts in the folder of `pane`, by default the session's current one. The pane
    /// is settled before the wait for its folder, so moving on meanwhile changes nothing. `focus`
    /// is asked after that wait: false makes the tab without making it the active one. Returns
    /// the new tab's id.
    @discardableResult
    func newWindow(_ sid: String, label: String? = nil, from pane: String? = nil,
                   focus: @MainActor () -> Bool = { true }) async -> String? {
        var folder: String?
        if let pane = pane ?? currentPane(in: sid) { folder = await self.folder(of: pane, in: sid) }
        var p: JSONObject = ["session_id": sid, "layout": PaneFolder.shell(in: folder), "focus": focus()]
        if let label, !label.isEmpty { p["window_label"] = label }
        let made = await act("open a tab", session: sid) { try await self.control.call("session.new_window", p) }
        return made?.str("window_id")
    }

    /// The new pane starts in the anchor's folder. `before`: it goes left of or above the anchor
    /// (Split Pane Left and Up). `focus` as in `newWindow`. Returns the new pane's id.
    @discardableResult
    func split(_ sid: String, anchor: String, vertical: Bool, before: Bool = false,
               focus: @MainActor () -> Bool = { true }) async -> String? {
        let layout = PaneFolder.shell(in: await folder(of: anchor, in: sid))
        let focused = focus()
        let made = await act("split the pane", session: sid) {
            try await self.control.call("session.new_split", [
                "session_id": sid, "anchor_id": anchor, "direction": vertical ? "vertical" : "horizontal",
                "side": before ? "before" : "after", "ratio": 0.5, "focus": focused, "layout": layout,
            ])
        }
        return (made?["block_ids"] as? [Any])?.first as? String
    }

    /// A close the person asked for, as the server takes it: from revision 20 with the field that
    /// lets Undo Close bring it back (`RexAPI.undoFields`, `client.undo_close`). Never for a close
    /// the app makes by itself (a placeholder, a tunnel, the helper's setup tab).
    func personsClose(_ payload: JSONObject) -> JSONObject {
        payload.merging(RexAPI.undoFields(revision: capabilities.revision)) { _, new in new }
    }

    func closeBlock(_ sid: String, _ bid: String) async {
        guard mayClose(sid, { $0 == self.views[sid]?.windowContaining(block: bid)?.id }) else { return }
        let undo = beginClose(sid, [bid])
        guard await act("close the pane", session: sid, {
            try await self.control.call("block.close", self.personsClose(["session_id": sid, "block_id": bid]))
        }) != nil else { return }
        offerUndo(undo, "Pane closed.")
    }

    /// True when the server closed it.
    @discardableResult
    func closeWindow(_ sid: String, _ wid: String) async -> Bool {
        guard mayClose(sid, { $0 == wid }) else { return false }
        let undo = beginClose(sid, views[sid]?.window(wid)?.allBlocks.map(\.id) ?? [])
        guard await sendClose(sid, wid) else { return false }
        offerUndo(undo, "Tab closed.")
        return true
    }

    /// Close Other Tabs, once the answer to its question `q` may close them. Several closes are
    /// several undos, so only a single one offers it. Each close waits for the one before, and
    /// the series ends when it may not go on (`mayGoOn`).
    func closeWindows(_ sid: String, _ ids: [String], asked q: CloseQuestion) async {
        guard mayClose(sid, { ids.contains($0) }) else { return }
        if ids.count == 1 {
            await closeWindow(sid, ids[0])
            return
        }
        for wid in ids {
            guard mayGoOn(q, to: wid) else { return }
            _ = beginClose(sid, [])
            _ = await sendClose(sid, wid)
        }
    }

    /// False, and said so, when the close would end a tab whose saved text shows: what runs in it now,
    /// nobody sees. Without a connection the close fails in its own words. `tab`: whether it would end
    /// that tab of the session.
    func mayClose(_ sid: String, _ tab: (String) -> Bool) -> Bool {
        guard phase.problem == nil, savedTabs?(self).contains(where: { $0.sessionID == sid && tab($0.windowID) }) == true else { return true }
        Notice.shared.show(Messages.notClosed, style: .neutral)
        return false
    }

    private func sendClose(_ sid: String, _ wid: String) async -> Bool {
        await act("close the tab", session: sid) {
            try await self.control.call("session.close_window", self.personsClose(["session_id": sid, "window_id": wid]))
        } != nil
    }

    func destroySession(_ sid: String) async {
        guard mayClose(sid, { _ in true }) else { return }
        let undo = beginClose(sid, views[sid]?.windows.flatMap(\.allBlocks).map(\.id) ?? [])
        // Only drop it locally once the server agrees.
        guard await act("close the session", session: nil, {
            try await self.control.call("session.destroy", self.personsClose(["session_id": sid]))
        }) != nil else { return }
        sessionWent(sid)
        offerUndo(undo, "Session closed.")
    }

    /// The person's close of these panes is about to be sent: an Undo notice for an earlier one
    /// goes now, since the server undoes only the newest. The token offers Undo for this one,
    /// nil when the server may not keep it (`CloseUndo.keeps`).
    func beginClose(_ sid: String, _ blocks: [String]) -> CloseUndo.Token? {
        retireUndo()
        let token = closeUndo.begin(blocks: Set(blocks), connection: connectionSerial)
        return CloseUndo.keeps(attached: attachedOn[sid] == connectionSerial, panes: blocks.map(currentMeta)) ? token : nil
    }

    /// Says what closed, with Undo, while that is still the close the server would undo.
    func offerUndo(_ token: CloseUndo.Token?, _ text: String) {
        guard let token, canUndoClose, isNewestClose(token) else { return }
        Notice.shared.show(text, style: .neutral, action: Notice.Action(title: "Undo") { [weak self] in
            if let self { self.undoAsked?(self, token) }
        })
        undoNotice = Notice.shared.lastPlain
    }

    func isNewestClose(_ token: CloseUndo.Token) -> Bool {
        control.state == .connected && closeUndo.isNewest(token, connection: connectionSerial)
    }

    /// The server freed a block: a close that held it can't be undone.
    func closedBlockFreed(_ bid: String) {
        if closeUndo.freed(bid) { retireUndo() }
    }

    private func retireUndo() {
        closeUndo.retire()
        if let undoNotice { Notice.shared.withdraw(undoNotice) }
        undoNotice = nil
    }

    /// Whether this server can undo a close (`client.undo_close`, revision 20) now.
    var canUndoClose: Bool { phase == .online && capabilities.supports(RexAPI.undoClose) }

    /// Undo Close: the server reopens this client's newest undoable close (a pane, a tab or a
    /// session) and says where it is. Nil, after a notice, when there was nothing to reopen or
    /// the call failed.
    func undoClose() async -> (session: String, window: String?, block: String?)? {
        retireUndo()
        do {
            let r = try await control.call("client.undo_close")
            guard let sid = r.str("session_id") else { return nil }
            refreshView(sid)
            return (sid, r.str("window_id"), r.str("block_id"))
        } catch let e as RexError where e.code == "not_found" {
            // The ordinary answer to Undo with nothing left: said lightly.
            Notice.shared.show("Nothing to undo.")
            return nil
        } catch {
            Notice.shared.show(Messages.couldNot("undo the close", error, computer: config.name))
            return nil
        }
    }

    func renameSession(_ sid: String, _ label: String) async {
        await act("rename the session", session: sid) { try await self.control.call("session.set_label", ["session_id": sid, "label": label]) }
    }

    func renameWindow(_ sid: String, _ wid: String, _ label: String) async {
        await act("rename the tab", session: sid) {
            try await self.control.call("session.set_window_label", ["session_id": sid, "window_id": wid, "label": label])
        }
    }

    func focus(_ sid: String, block: String) async {
        _ = try? await control.call("session.focus_block", ["session_id": sid, "block_id": block])
    }

    func focusWindow(_ sid: String, _ wid: String) async {
        _ = try? await control.call("session.focus_window", ["session_id": sid, "window_id": wid])
    }

    func zoom(_ sid: String, block: String, on: Bool?) async {
        var p: JSONObject = ["session_id": sid, "block_id": block]
        if let on { p["zoom"] = on }
        await act("zoom the pane", session: sid) { try await self.control.call("session.zoom_block", p) }
    }

    func resizePane(_ sid: String, direction: String, before: String, after: String, ratio: Double) async {
        await act("resize the pane", session: sid) {
            try await self.control.call("session.resize_pane", [
                "session_id": sid, "direction": direction, "before_block_id": before, "after_block_id": after,
                "ratio": min(max(ratio, 0.05), 0.95),
            ])
        }
    }

    /// The last lines of a pane as plain text (tab overview cards).
    func preview(_ sid: String, _ bid: String, lines: Int = 16) async -> String? {
        // Nothing is asked of a pane with no terminal: its creator may mean something else by `format`.
        if let b = blockInfo(session: sid, block: bid), !drawsAsTerminal(b) { return nil }
        let window = 6000
        guard let r = try? await paneCall("com.superlogical.terminal.format", session: sid, block: bid,
                                          args: ["format": "text", "trim": true, "max_bytes": window]) else { return nil }
        var text = r.str("content") ?? ""
        if let id = r.int("id"), let total = r.int("total"), total > window,
           let tail = try? await paneCall("com.superlogical.terminal.blob_read", session: sid, block: bid,
                                          args: ["id": id, "offset": total - window, "max_bytes": window]) {
            text = tail.str("data") ?? text
        }
        let rows = text.split(separator: "\n", omittingEmptySubsequences: false)
        var trimmed = rows[...]
        while let last = trimmed.last, last.trimmingCharacters(in: .whitespaces).isEmpty { trimmed = trimmed.dropLast() }
        return trimmed.suffix(lines).joined(separator: "\n")
    }

    /// Reads a pane's whole output for a share (`OutputReader`): before each request it waits
    /// while any pane on this server has typed input on its way, and it stops on a new
    /// `connectionSerial`. `source` stands in for this connection in tests.
    func formatChunks(_ sid: String, _ bid: String, form: OutputForm, reader: OutputReader,
                      from source: OutputSource? = nil) async throws(OutputReadFailure) {
        try await reader.read(form, session: sid, block: bid, from: source ?? self)
    }

    func clear(_ sid: String, _ bid: String) async {
        // A file viewer's screen is its program's, and nothing would draw it again.
        guard blockInfo(session: sid, block: bid)?.isShell != false else { return }
        await act("clear the pane", session: nil) {
            try await self.control.blockCall("com.superlogical.terminal.clear", session: sid, block: bid)
        }
    }

    /// Runs a configuration-file action with no pane (`client.action` without `session_id`),
    /// picked from the palette with no tab on screen. Without a connection, or on a later one than
    /// `serial`, which it was asked for on, it fails at once and is never sent later. Returns the
    /// client actions the server asks this client to perform.
    func runAction(name: String, args: JSONObject?, on serial: Int) async throws -> [JSONObject] {
        guard control.state == .connected, connectionSerial == serial else { throw RexError.unsent("not connected") }
        var p: JSONObject = ["action": name, "origin": TerminalStream.ActionOrigin.palette.rawValue]
        if let args, !args.isEmpty { p["args"] = args }
        return try await control.call("client.action", p).arr("client_actions")
    }

    // MARK: Derived

    struct AgentRow: Identifiable {
        var id: String { blockID }
        var sessionID: String
        var windowID: String
        var blockID: String
        var kind: AgentKind?
        var status: ProgramStatus?
        var title: String
        var place: String
    }

    var agents: [AgentRow] {
        var rows: [AgentRow] = []
        for s in sessions {
            guard let v = views[s.id] else { continue }
            for w in v.windows {
                for b in w.allBlocks where b.isTerminal {
                    let m = meta[b.id] ?? BlockMeta()
                    guard m.agentKind != nil || m.topStatus != nil else { continue }
                    rows.append(AgentRow(sessionID: s.id, windowID: w.id, blockID: b.id, kind: m.agentKind,
                                         status: m.topStatus, title: m.title ?? b.label,
                                         place: [v.label, w.label].filter { !$0.isEmpty }.joined(separator: " › ")))
                }
            }
        }
        let rank = ["blocked": 0, "error": 1, "working": 2, "done": 3, "idle": 4]
        return rows.sorted { (rank[$0.status?.state ?? "idle"] ?? 5) < (rank[$1.status?.state ?? "idle"] ?? 5) }
    }

    func windowStatus(_ w: WindowInfo) -> ProgramStatus? {
        let rank = ["blocked": 5, "error": 4, "working": 3, "done": 2, "idle": 1]
        return w.allBlocks.compactMap { meta[$0.id]?.topStatus }.max { (rank[$0.state] ?? 0) < (rank[$1.state] ?? 0) }
    }

    func windowAgent(_ w: WindowInfo) -> AgentKind? {
        w.allBlocks.lazy.compactMap { self.meta[$0.id]?.agentKind }.first
    }

    /// An agent runs in one of the tab's panes, also one of a kind the app has no name for.
    func windowHasAgent(_ w: WindowInfo) -> Bool {
        w.allBlocks.contains { holdsAgent($0.id) }
    }

    /// An agent runs in the pane, also one that isn't on screen yet (`pendingMeta`). One that left
    /// counts until the screen shows that, so a status that flickers changes nothing.
    func holdsAgent(_ bid: String) -> Bool {
        pendingMeta[bid]?.hasAgent == true || meta[bid]?.hasAgent == true
    }
}

extension ServerConnection: OutputSource {
    func outputCall(_ method: String, session: String, block: String, args: JSONObject) async throws -> JSONObject {
        try await paneCall(method, session: session, block: block, args: args)
    }

    var outputConnected: Bool { control.state == .connected }

    func inputIdle() async { await control.inputActivity.idle() }
}
