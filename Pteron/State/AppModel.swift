import CryptoKit
import GlanceModel
import SwiftUI
@_spi(Sample) import RexKit

struct Selection: Hashable, Codable {
    var serverID: UUID
    var sessionID: String
    var windowID: String
}

/// A short, unobtrusive notice (e.g. an action the server refused). One at a time; fades on its own.
/// A notice can carry one button (Retry), and a running job's notice shows its progress with
/// Cancel.
///
/// It draws on the app's screen, or on the sheet on top when that sheet hosts it (`Host`), so it
/// shows where the user is looking, once.
///
/// Two places feed it:
/// - **The slot**: plain notices (`show`), and a transfer's progress (`showProgress`). A plain
///   notice shows its full time: progress that comes meanwhile waits and shows when it hides.
/// - **The job lane**: one long job at a time (a share of a pane's whole output). Its progress
///   shows whenever the slot is empty, so a plain notice over it shows its full time and the job's
///   progress and Cancel come back after. A second job waits until the first ends.
@MainActor
@Observable
final class Notice {
    static let shared = Notice()
    /// An error (an action the server refused) or plain news.
    enum Style { case error, neutral }

    struct Action {
        var title: String
        /// Taps this soon after the notice shows do nothing: they were meant for what is under
        /// it. For a notice nobody at this phone caused.
        var settles: TimeInterval = 0
        var run: @MainActor () -> Void

        static func copy(_ text: String) -> Action { Action(title: "Copy") { UIPasteboard.general.string = text } }
    }

    /// A job in the lane (`beginJob`).
    struct JobID: Hashable {
        fileprivate let raw: Int
    }

    private(set) var message: String?
    private(set) var style = Style.error
    /// 0...1 while a job runs; nil for a plain notice.
    private(set) var progress: Double?
    /// The notice's button: its title is observed, the action is not.
    private(set) var actionTitle: String?
    @ObservationIgnored private var action: Action?
    @ObservationIgnored private var shownAt = Date.distantPast
    @ObservationIgnored private var hide: Task<Void, Never>?
    /// How long a plain notice shows, without and with a button. Tests shorten them.
    @ObservationIgnored var plainSeconds = 3.5
    @ObservationIgnored var actionSeconds = 6.0

    /// What the slot holds.
    private enum Slot {
        case empty
        case plain(String, Style, Action?)
        case progress(String, Double, Action)
    }
    @ObservationIgnored private var slot = Slot.empty
    /// One plain notice, whatever it says: another may say the same.
    struct PlainID: Equatable {
        fileprivate let raw: Int
    }
    /// The last plain notice shown.
    @ObservationIgnored private(set) var lastPlain = PlainID(raw: 0)
    /// Progress that came while a plain notice was up; it shows when that notice hides.
    @ObservationIgnored private var heldProgress: (text: String, fraction: Double, cancel: Action)?

    private struct Job {
        var id: JobID
        var text: String
        /// Nil for a job that shows no progress (`tryBeginJob`).
        var fraction: Double?
        /// Nil for a job that can't be cancelled from here.
        var cancel: Action?
        /// A job shows from its first `progress`, so one that ends at once never shows.
        var shown: Bool
    }
    @ObservationIgnored private var job: Job?
    @ObservationIgnored private var nextJob = 0

    /// A place that draws the notice: a sheet over the app's screen that shows notices itself
    /// (`noticeHost`), so what its actions start (a download's progress and Cancel, an error)
    /// shows on the sheet, not under it.
    struct Host: Hashable {
        fileprivate let raw: Int
    }
    /// The sheets that host the notice, oldest first. Only the newest draws it; with none, the
    /// app's screen does.
    private(set) var hosts: [Host] = []
    @ObservationIgnored private var nextHost = 0
    /// Jobs waiting for the lane, oldest first.
    @ObservationIgnored private var laneWaiters: [(id: Int, resume: CheckedContinuation<Bool, Never>)] = []

    func show(_ text: String, style: Style = .error, action: Action? = nil) {
        slot = .plain(text, style, action)
        lastPlain = PlainID(raw: lastPlain.raw + 1)
        shownAt = Date()
        heldProgress = nil
        hide?.cancel()
        // Long enough to reach a button.
        let wait = action == nil ? plainSeconds : actionSeconds
        hide = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.plainHid()
        }
        render()
    }

    /// A transfer's progress: `text` with its progress and a Cancel button. It stays until the next
    /// `show` or `dismiss`. A plain notice that is up stays up: this shows when it hides.
    func showProgress(_ text: String, fraction: Double, cancel: @escaping @MainActor () -> Void) {
        let a = Action(title: "Cancel", run: cancel)
        if case .plain = slot {
            heldProgress = (text, fraction, a)
            return
        }
        hide?.cancel()
        slot = .progress(text, fraction, a)
        render()
    }

    /// Puts the slot away. A job in the lane shows again.
    func dismiss() {
        hide?.cancel()
        slot = .empty
        heldProgress = nil
        render()
    }

    /// Puts away the transfer progress that says `text`, and nothing else: a notice that came
    /// since stays.
    func dismissProgress(_ text: String) {
        if case .progress(let t, _, _) = slot, t == text {
            dismiss()
        } else if heldProgress?.text == text {
            heldProgress = nil
        }
    }

    /// Puts away the plain notice that says `text` before its time, and nothing else: what it
    /// held back shows now. A new download takes the place of its cancelled one's note this way,
    /// so its progress shows at once.
    func withdraw(_ text: String) {
        guard case .plain(let t, _, _) = slot, t == text else { return }
        hide?.cancel()
        plainHid()
    }

    /// The same for one notice and no other with its words.
    func withdraw(_ id: PlainID) {
        guard case .plain = slot, id == lastPlain else { return }
        hide?.cancel()
        plainHid()
    }

    /// Puts the notice away and runs its button's action. A job's Cancel leaves its progress up
    /// until the job ends.
    func runAction() {
        if case .empty = slot {
            job?.cancel?.run()
            return
        }
        let a = action
        guard Date().timeIntervalSince(shownAt) >= a?.settles ?? 0 else { return }
        dismiss()
        a?.run()
    }

    private func plainHid() {
        hide = nil
        if let p = heldProgress {
            heldProgress = nil
            slot = .progress(p.text, p.fraction, p.cancel)
        } else {
            slot = .empty
        }
        render()
    }

    // MARK: Hosts

    /// A sheet that hosts the notice came: it draws the notice from now on.
    func claimHost() -> Host {
        nextHost += 1
        let h = Host(raw: nextHost)
        hosts.append(h)
        return h
    }

    /// The sheet went: the host under it, or the app's screen, draws the notice again.
    func releaseHost(_ h: Host) {
        hosts.removeAll { $0 == h }
    }

    /// Whether the banner of `host` draws the notice; nil is the app's screen. Exactly one does.
    func draws(in host: Host?) -> Bool { host == hosts.last }

    // MARK: Job lane

    /// Takes the lane for a job, waiting while another job holds it. Nil when the waiting task is
    /// cancelled first. The job shows from its first `progress`, with `text` and Cancel.
    func beginJob(text: String, cancel: @escaping @MainActor () -> Void) async -> JobID? {
        nextJob += 1
        let raw = nextJob
        if job != nil {
            let got = await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled { c.resume(returning: false) } else { laneWaiters.append((raw, c)) }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.dropWaiter(raw) }
            }
            guard got, !Task.isCancelled else {
                if got { passLane() }
                return nil
            }
        }
        let id = JobID(raw: raw)
        job = Job(id: id, text: text, fraction: 0, cancel: Action(title: "Cancel", run: cancel), shown: false)
        return id
    }

    /// Takes the lane for a short job with no progress and no button (an action running on the
    /// server), shown at once while the slot is empty. Nil, and nothing waits, while another job
    /// holds the lane: such a job is long, and this one says only that something runs.
    func tryBeginJob(text: String) -> JobID? {
        guard job == nil else { return nil }
        nextJob += 1
        let id = JobID(raw: nextJob)
        job = Job(id: id, text: text, fraction: nil, cancel: nil, shown: true)
        if case .empty = slot { render() }
        return id
    }

    /// The job's progress, 0...1, and optionally new text. It shows when the slot is empty.
    func progress(_ id: JobID, fraction: Double, text: String? = nil) {
        guard var j = job, j.id == id else { return }
        j.fraction = fraction
        if let text { j.text = text }
        j.shown = true
        job = j
        if case .empty = slot { render() }
    }

    /// The job is over: its progress goes, and the next job waiting gets the lane.
    func endJob(_ id: JobID) {
        guard job?.id == id else { return }
        job = nil
        render()
        passLane()
    }

    /// A plain notice is up.
    var plainShown: Bool { if case .plain = slot { true } else { false } }

    /// True while a job holds the lane.
    var jobRunning: Bool { job != nil }

    private func passLane() {
        guard job == nil, !laneWaiters.isEmpty else { return }
        laneWaiters.removeFirst().resume.resume(returning: true)
    }

    private func dropWaiter(_ raw: Int) {
        guard let i = laneWaiters.firstIndex(where: { $0.id == raw }) else { return }
        laneWaiters.remove(at: i).resume.resume(returning: false)
    }

    // MARK: What shows

    private func render() {
        var next: (String, Style, Double?, Action?)?
        switch slot {
        case .plain(let text, let style, let a): next = (text, style, nil, a)
        case .progress(let text, let f, let a): next = (text, .neutral, f, a)
        case .empty:
            if let j = job, j.shown { next = (j.text, .neutral, j.fraction, j.cancel) }
        }
        guard let next else {
            if message != nil { message = nil }
            if progress != nil { progress = nil }
            action = nil
            if actionTitle != nil { actionTitle = nil }
            return
        }
        if style != next.1 { style = next.1 }
        if message != next.0 { message = next.0 }
        if progress != next.2 { progress = next.2 }
        action = next.3
        if actionTitle != next.3?.title { actionTitle = next.3?.title }
    }
}

/// App-wide actions triggered by keyboard shortcuts, gestures and menus.
/// Senders call `AppModel.perform(_:)`; the visible WindowScreen/RootView executes them.
enum RexCommand: Equatable {
    case newTab, newSession, splitRight, splitDown, closePane, closeTab, renameTab
    /// Splits with the new pane before the active one (`pane.split.left`, `pane.split.up`).
    case splitLeft, splitUp
    /// The session beside the one on screen, in sidebar order (`session.next`, `session.previous`).
    case nextSession, previousSession
    /// The session on screen: the rename alert, or the close question (`session.rename`,
    /// `session.close`).
    case renameSession, closeSession
    /// Asks before closing the session's other tabs (`client.tab.close_others`).
    case closeOtherTabs
    /// Settings → Add Computer (`client.host.add`).
    case addComputer
    /// The New Task sheet (`client.tab.new_task`, the app's own).
    case newTask
    case nextTab, previousTab, goToTab(Int), nextPane, previousPane
    case toggleZoom, clear, toggleSidebar, toggleAgents, tabOverview, jumpToWaiting
    /// The next agent that waits, failed or finished (`NextAgent`; `client.agents.next`, the app's own).
    case nextAgent
    /// The pane shown before this one, or the one Navigate Back left (`client.navigate.back`,
    /// `client.navigate.forward`; `NavHistory`).
    case navigateBack, navigateForward
    /// Reopens the newest close made from this phone (`session.undo_close`; revision 20).
    case undoClose
    case fontBigger, fontSmaller, fontReset, settings
    /// Find in the active pane's history (`client.find.*`).
    case find(FindStep)
    /// The pane commands of Arrange (`pane.balance`, `pane.close_others`, `pane.move_to_*`).
    case balanceSplits, closeOtherPanes, moveToTab, moveToNewTab
    /// Minimizes the active pane's floating window, or every one the tab can spare
    /// (`pane.minimize_floating`, `pane.minimize_all_floating`).
    case minimizeFloat, minimizeAllFloats
    /// Moves the tab one place forward (+1) or back (-1) in its session (`client.tab.move.*`).
    case moveTab(Int)
    /// Move Tab to Session…: the palette lists the computer's other sessions, and the one picked
    /// takes the tab (`client.tab.move_to_session`, the app's own).
    case moveTabToSession
    /// Opens the palette (`pane.go_to`, `session.switch`, `client.palette.toggle`).
    case goTo(GoToScope)
}

/// What a find key asks for.
enum FindStep: Equatable {
    /// Open find (or, while its field edits, select the field's text).
    case open
    /// The next match, toward older output. With find closed it does nothing.
    case next
    /// The previous match, toward newer output.
    case previous
}

struct CommandRequest: Equatable {
    let id = UUID()
    let command: RexCommand
    /// It runs a turn later, so it carries who asked (`ActOrigin`).
    let byPerson = ActOrigin.byPerson
}

/// A request to put a tab on screen (a tapped push or toast). RootView shows it.
struct OpenRequest: Equatable {
    let id = UUID()
    let selection: Selection
    /// As in `CommandRequest`.
    let byPerson = ActOrigin.byPerson
}

@MainActor
@Observable
final class AppModel {
    /// Latest requested command; observe with `.onChange(of: model.lastCommand)`.
    var lastCommand: CommandRequest?
    func perform(_ command: RexCommand) { lastCommand = CommandRequest(command: command) }

    var servers: [ServerConnection] = [] {
        didSet {
            for s in servers where s.viewsChanged == nil {
                s.viewsChanged = { [weak self] s, old in
                    self?.viewsChanged(on: s, old: old)
                    self?.shareListMayHaveChanged()
                    // What waits for a pane whose place wasn't known.
                    self?.share.check()
                }
                s.paneRenamed = { [weak self] in self?.shareListMayHaveChanged() }
                s.paneNews = { [weak self] s, block, meta in self?.tasks.heard(server: s.id, block: block, meta) }
                s.tabMoved = { [weak self] s, move in self?.tabMoved(on: s, move) }
                s.tabMoving = { [weak self] s, moving in self?.tabMoving(on: s, moving) }
                s.shownTab = { [weak self, weak s] in
                    guard let sel = self?.selection, sel.serverID == s?.id else { return nil }
                    return (sel.sessionID, sel.windowID)
                }
            }
        }
    }
    /// The tab on screen. Remembered, so the next launch opens it again; not in a test launch
    /// (`-autoOpen`), whose throwaway session must not replace the tab the owner had open.
    var selection: Selection? {
        didSet {
            guard let selection, selection != oldValue else { return }
            // Whatever tab shows now, it is no longer on its way from Navigate Back.
            arriving = nil
            noteVisit()
            recentTabs = TabHistory.visiting(selection, recentTabs)
            shareListMayHaveChanged()
            guard !Self.isTestLaunch else { return }
            // The sample computer's tabs are never remembered: its content starts fresh.
            if !SampleComputer.isSample(selection.serverID) { prefs.lastSelection = selection }
            saveRecentTabs()
        }
    }
    /// Saves the tabs viewed, without the sample computer's.
    private func saveRecentTabs() {
        prefs.recentTabs = recentTabs.filter { !SampleComputer.isSample($0.serverID) }
    }
    /// The tabs viewed, newest first, for what to show when the one on screen closes. Saved
    /// across launches, except in a test launch, which starts empty and keeps only what it opened.
    @ObservationIgnored private(set) var recentTabs: [Selection] = []
    /// `-autoOpen`, or `-sample` in a Debug build.
    private static let isTestLaunch: Bool = {
        if LaunchTab.autoOpen != nil { return true }
        #if DEBUG
        if debugSample != nil { return true }
        #endif
        return false
    }()
    /// The pane shown when only one pane fits (compact width), per window.
    var focusedPane: [String: String] = [:] {
        didSet {
            noteVisit()
            awake.chose()
        }
    }
    /// The panes this phone showed, for Navigate Back and Forward (`NavHistory`). Not saved: a
    /// launch starts it empty, as the Mac's server does after a restart.
    @ObservationIgnored private(set) var navHistory = NavHistory()
    @ObservationIgnored private var visitPending = false
    /// The place Navigate Back or Forward is opening, until its tab is selected: what changes
    /// before that (its pane set in `openPane`) is not a place of its own.
    @ObservationIgnored private var arriving: NavPlace?
    var showSettings = false
    /// The Agents sheet is up (`AgentsSheet`): the sidebar's Agents list, for a layout without
    /// the sidebar. Open it with `showAgents()`.
    var agentsShown = false

    /// Shows every agent in a sheet: the same list, order and actions as the sidebar's Agents
    /// mode. For callers with no sidebar to show it in (tab mode's session menu, ⌘., the board's
    /// "+K more"); the sidebar keeps its own Agents mode. Does nothing while Settings or the
    /// scanner is up, which would hold the one sheet the root can show.
    func showAgents() {
        guard !showSettings, !showPairing, newTask == nil else { return }
        agentsShown = true
    }

    /// The machine whose ports are up in a sheet (`PortsSheet`), for tab mode, where no sidebar
    /// header holds them. Open it with `showPorts(_:)`.
    var portsShown: UUID?

    /// Shows a machine's ports in a sheet: the list its sidebar header opens. Does nothing while
    /// another sheet or the scanner is up, which would hold the one sheet the root can show.
    func showPorts(_ id: UUID) {
        guard !showSettings, !showPairing, !agentsShown, newTask == nil, server(id) != nil else { return }
        portsShown = id
    }

    /// The New Task sheet while it is up. Open it with `showNewTask()`, and close it with
    /// `closeNewTask()`, which keeps its message.
    var newTask: NewTaskModel?

    /// Keeps the screen on: the one owner of the idle timer. Tests put their own.
    @ObservationIgnored var awake = ScreenAwake()
    /// The agent board covers the tab (`TentBoard`). Toasts stay away meanwhile.
    var boardShown = false
    /// The palette while it is open (Go to Anything, Change Session, the commands); nil closed.
    var goTo: GoToModel?
    /// The card that asks about an action a control, a widget or a shortcut named. `openAction` shows it.
    var runAction: RunActionModel?
    /// A link to an action that waits for the screen to be free.
    @ObservationIgnored var actionHeld: Task<Void, Never>?
    /// The latest card, and every earlier one whose run goes on.
    @ObservationIgnored var actionCards: [RunActionModel] = []
    /// How runs without a card ended while the app was not in front, to be said there.
    @ObservationIgnored var actionNews: [RunActionModel.Outcome] = []
    /// Whether the app is active. Tests put their own.
    @ObservationIgnored var appActive: @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }
    /// Whether something is on the screen that the card can't come over. Tests put their own.
    @ObservationIgnored lazy var actionCovered: @MainActor () -> Bool = { [weak self] in self?.screenTaken ?? true }
    /// Writes the list of actions a control can be given.
    @ObservationIgnored let actionList: ActionListWriter
    /// Opens, runs and closes the palette, and keeps what outlives it: the runs a server's
    /// question may belong to, the questions waiting their turn, the keyboard hold.
    @ObservationIgnored private(set) lazy var palette = GoToCenter(model: self)
    /// The "Pair via QR Code" scanner, opened from the screen shown when there are no servers.
    var showPairing = false
    /// A full-screen cover of the root's is up: pairing or an install. The panes under it get no
    /// sign of it from UIKit (`TerminalHost.underCover`), so a new cover there goes in here.
    var coverShown: Bool { showPairing || helperSetup.active != nil }
    /// The setup guide while it covers the app (`OnboardingCover`), and where it starts: the
    /// welcome on a first run, the checklist from Setup Guide. Nil the rest of the time.
    var guide: OnboardingStart?

    /// Setup Guide (the empty state, Settings → About): the checklist, over the app.
    func openGuide() {
        showSettings = false
        guide = .checklist
    }

    /// Not Now, or a computer was added: the guide goes, and the first run is over for good.
    func closeGuide() {
        guide = nil
        if !prefs.onboardingDone { prefs.onboardingDone = true }
    }
    @ObservationIgnored private var landing: Task<Void, Never>?
    /// A computer picked from the sidebar's known hosts: the scanner opens straight at its check.
    var pairingStart: PairingStart?

    struct PairingStart: Equatable {
        var candidate: PairingCode.Candidate
        var name: String
        /// The sample computer's code was typed (`SampleComputer.code`).
        var sample = false
    }

    /// Opens the pairing flow at an address, as if its code had been scanned: the check, the
    /// identity card, Add & Open. `name` is the card's starting name (the host's label); without one
    /// it comes from the address. Does nothing for an address that isn't an https server address.
    /// `guessed`: the address was worked out (`PairingCode.candidate`), so a failed check says to
    /// pair with a code and never offers to add it.
    func startPairing(prefilled address: URL, name: String? = nil, guessed: Bool = false) {
        guard let url = PairingCode.address(from: address.absoluteString) else { return }
        pairingStart = PairingStart(candidate: PairingCode.Candidate(url: url, guessed: guessed),
                                    name: name ?? ServerConfig.name(for: url))
        showPairing = true
    }

    /// The same flow for an address typed in Settings → Add Computer, whose own pairing sheet
    /// presents it there (Settings is up, so the root's can't). Typed, so it may be http, and
    /// it is never `guessed`: a failed check keeps its offers. A blank name comes from the address.
    func preparePairing(typed url: URL, name: String) {
        let typed = name.trimmingCharacters(in: .whitespaces)
        pairingStart = PairingStart(candidate: PairingCode.Candidate(url: url, guessed: false, typed: true),
                                    name: typed.isEmpty ? ServerConfig.name(for: url) : typed)
    }
    /// The sample computer's code, typed in Settings → Add Computer or opened as a link: its card,
    /// as if scanned.
    func prepareSamplePairing() {
        let url = URL(string: SampleComputer.config.url)!
        pairingStart = PairingStart(candidate: PairingCode.Candidate(url: url, guessed: false),
                                    name: SampleComputer.name, sample: true)
    }
    /// The page Settings opens at next; Settings clears it.
    var settingsStart: SettingsPage?
    @ObservationIgnored let prefs: Prefs
    @ObservationIgnored let notifier = AgentNotifier()
    /// Clears delivered notifications about agents that no longer wait. Tests put a stand-in's.
    @ObservationIgnored var tidy = NotificationTidier() {
        didSet { connectTidy() }
    }
    /// Push registration with each server's Beacon.
    @ObservationIgnored let push: PushRegistrar
    /// Installing Beacon on a server from here.
    @ObservationIgnored let helperSetup: HelperSetupCenter
    /// Latest request to show a tab; RootView observes it.
    var openRequest: OpenRequest?

    /// The phone's network. Nil in tests and the test host.
    @ObservationIgnored let network: NetworkWatch?
    /// What happened to the connections, kept across launches. Nil in tests and the test host.
    @ObservationIgnored let connectionLog: ConnectionLog?
    /// What the servers share when they reconnect: the budget of attempts for servers that are
    /// down, and the breaker that tries one server when several stop answering together.
    @ObservationIgnored let reconnect = ReconnectGovernor()
    /// Tells a real change of route from the path's other reports, once it has settled.
    @ObservationIgnored let route = RouteWatch()
    /// Writes the snapshot the widgets read. It does nothing in tests, the test host and test
    /// launches (`GlanceWriter.Mode`).
    @ObservationIgnored let glance: GlanceWriter
    /// Sends each written snapshot on to the watch. It only sends, and knows nothing of this model.
    @ObservationIgnored let bridge: GlanceBridge
    /// Face ID before the app shows anything, when the person asked for it.
    @ObservationIgnored let lock: AppLock
    @ObservationIgnored private(set) lazy var lockCover = LockCover(model: self)
    /// Answers an action from the watch: Enter or Interrupt for one waiting agent.
    @ObservationIgnored let actions = GlanceActions()
    /// Sends a reply from a finished agent's notification.
    @ObservationIgnored private(set) lazy var replies = ReplySender(compose: compose, actions: actions, holding: { [weak self] server, block in
        self?.server(server)?.session(holding: block)
    }, answered: { [weak self] server, block, result in
        await self?.results.answered(result, in: .init(server: server, block: block))
    })
    /// The tasks whose message may not have arrived yet, and the messages that came back.
    @ObservationIgnored let tasks = PendingTasks()
    /// Opens computers' dev servers on the phone, one browser at a time.
    @ObservationIgnored let forward = PortForward()
    /// The fs blocks folder transfers make, one per transfer (`TreeBlocks`).
    @ObservationIgnored let treeBlocks = TreeBlocks()
    /// The panes' drafts, and the one way for anything but typing to add to them.
    @ObservationIgnored let compose: ComposeIntake
    /// The messages sent to agents, to use again.
    @ObservationIgnored let messages: RecentMessages
    /// What other apps share to an agent, on its way to the agent's draft.
    @ObservationIgnored let share: ShareIntake
    /// The finished and failed agents the person has looked at.
    @ObservationIgnored let results: SeenResults
    /// What a row of each machine's ports list does: open, copy its link, show its pane, stop.
    @ObservationIgnored private(set) lazy var ports = PortActions(model: self)
    /// An agent's last answer, in a sheet (docs/last-answer.md).
    @ObservationIgnored private(set) lazy var answers = LastAnswers(app: self)
    /// Links that programs in a pane ask to open, each a short notice with Open.
    @ObservationIgnored private(set) lazy var links = makeLinks()
    /// The sample computer's world, one for as long as the sample is in the app
    /// (`SampleComputer`); nil otherwise.
    @ObservationIgnored private(set) var sampleRex: SampleRex?

    /// `connect: false` builds no servers (unit tests and the test host). With `connect`, the
    /// servers are built here and none is started: `sceneVisible()` starts them. `glance`: the
    /// snapshot's writer; without one, a writer that is on only in the app's own launches.
    /// `log`: the connection log (`ConnectionDiagnostics`); nil records nothing. `files`: what a
    /// launch of the person's own keeps on disk. `lock`: a test's own.
    init(prefs: Prefs, connect: Bool = true, glance: GlanceWriter? = nil, log: ConnectionLog? = nil, files: LaunchFiles = LaunchFiles(),
         lock: AppLock? = nil) {
        self.prefs = prefs
        // First of all that shows something: a launch with the setting on starts locked.
        #if DEBUG
        self.lock = lock ?? AppLock(on: connect && prefs.requireFaceID, parts: AppLock.simulated)
        #else
        self.lock = lock ?? AppLock(on: connect && prefs.requireFaceID)
        #endif
        recentTabs = Self.isTestLaunch ? [] : prefs.recentTabs
        connectionLog = log
        let mode = connect ? GlanceWriter.Mode.current() : .off
        // The App Group's container is looked up at the writer's first read or write, off the
        // main thread, not here on the launch path.
        // The session with the watch is made at the first written snapshot, not here.
        let bridge = GlanceBridge { WCSessionLink() }
        self.bridge = bridge
        var parts = GlanceWriter.Parts(reload: GlanceReload.all, wrote: bridge.wrote)
        #if DEBUG
        parts.wroteDemo = bridge.wroteDemo
        #endif
        self.glance = glance ?? GlanceWriter(mode: mode, parts: parts) { GlanceStore.shared() }
        // The app's own launches only: a test launch must not touch what waits to be sent.
        let kept = connect && files.areKept
        compose = ComposeIntake(store: kept ? DraftStore(folder: files.drafts) : nil)
        messages = RecentMessages(store: kept ? MessageStore(folder: files.drafts) : nil)
        share = ShareIntake(files: kept ? ShareFiles { ShareBox.shared() } : nil, compose: compose)
        results = SeenResults(store: kept ? SeenResultsStore(file: files.results) : nil)
        actionList = ActionListWriter(store: kept ? files.actions : nil, reload: GlanceReload.actions)
        // One fetcher for the release list: the installs use it, and so does the one check that
        // tells every computer's row which Beacon version is the latest.
        let fetcher = HelperReleaseFetcher.standard()
        push = PushRegistrar(prefs: prefs, deviceID: PushIdentity.deviceID(vendorID: UIDevice.current.identifierForVendor),
                             release: ReleaseCheck(fetcher: fetcher))
        helperSetup = HelperSetupCenter(push: push, prefs: prefs, fetcher: fetcher)
        network = connect ? NetworkWatch(log: log) : nil
        // The sample computer has no Beacon and never registers for push.
        push.servers = { [weak self] in self?.servers.filter { !$0.isSample } ?? [] }
        push.setup = helperSetup
        // An install's sheet takes the screen once Settings has closed.
        push.presentSetup = { [weak self] id, kind in
            self?.helperSetup.request(id, kind: kind)
            self?.showSettings = false
        }
        push.showSetup = { [weak self] id, details in
            self?.helperSetup.show(id, details: details)
            self?.showSettings = false
        }
        helperSetup.servers = { [weak self] in self?.servers.filter { !$0.isSample } ?? [] }
        helperSetup.sheetIsUp = { [weak self] in
            self?.showSettings == true || self?.showPairing == true || self?.agentsShown == true
                || self?.portsShown != nil || self?.newTask != nil || self?.runAction != nil
        }
        helperSetup.shownSession = { [weak self] server in
            guard let self else { return nil }
            if let sel = self.selection, sel.serverID == server.id { return sel.sessionID }
            return server.sessions.first?.id
        }
        network?.onChange = { [weak self] _ in self?.networkChanged() }
        launchPathExpensive = { [weak self] in
            guard let network = self?.network, network.isKnown else { return nil }
            return network.snapshot.expensive
        }
        // The path the app started on: where route changes are counted from, and what gives
        // the connections their deadlines (Wi-Fi or cellular) before any change of path.
        network?.onStart = { [weak self] snap in
            self?.route.report(snap.facts)
            // The sample computer is inside the app: no path or route is its news.
            for s in self?.servers ?? [] where !s.isSample { s.pathStarted() }
        }
        route.onChange = { [weak self] in
            for s in self?.servers ?? [] where !s.isSample { s.routeChanged() }
        }
        reconnect.onBreaker = { [weak self] open in
            log?.record(.breaker(open: open))
            self?.checkTunnel()
            if open { self?.probeTunnel() }
        }
        connectTidy()
        compose.places = { [weak self] in
            guard let self else { return nil }
            return (Set(self.servers.map(\.id)), { id in self.server(id).flatMap(Self.draftPlace) })
        }
        compose.inFront = { UIApplication.shared.applicationState == .active }
        compose.whenOpen = { [lock = self.lock] in lock.whenOpen(.reply, $0) }
        messages.servers = { [weak self] in self.map { Set($0.servers.map(\.id)) } }
        connectShare()
        connectResults()
        connectActionList()
        self.glance.source = { [weak self] in
            guard let self else { return [] }
            var only: String?
            if case .live(let label) = self.glance.mode { only = label }
            return GlanceSource.machines(self.servers, since: self.firstSeenWaiting(), only: only)
        }
        self.glance.palette = { [weak self] in self.map { GlanceSource.palette($0.prefs) } ?? .standard }
        self.glance.anyLive = { [weak self] in self?.servers.contains { GlanceSource.link($0) == .live } ?? false }
        connectActions(mode)
        connectLock()
        if connect { rebuildServers() }
        if connect, prefs.navigation == .sidebar {
            launchHold = Self.launchHasTab(last: prefs.lastSelection, servers: servers.map(\.id), autoOpen: Self.isTestLaunch)
        }
        // Read once, here: an existing user pays one saved flag at launch.
        if connect { guide = FirstRun.start(done: prefs.onboardingDone, servers: servers.count) }
        #if DEBUG
        // `-settings <page>` (testing): open Settings at launch, at that page.
        if connect, SettingsPage.debugLaunch != nil { showSettings = true }
        #endif
    }

    /// Pull to refresh: re-bootstrap every server that is up. Of those that are down, one is
    /// tried now (`ReconnectGovernor.refreshTarget`: the selected one, else the one the breaker
    /// tries, else the likeliest to answer); the others keep their schedules, and follow its
    /// welcome if the breaker held them.
    func refresh() async {
        startAllWaiting()
        let target = reconnect.refreshTarget()
        await withTaskGroup(of: Void.self) { g in
            for s in servers {
                let retry = s.control === target
                g.addTask { await s.refresh(retry: retry) }
            }
        }
    }

    func rebuildServers() {
        #if DEBUG
        // `-boardDemo` shows made-up agents: no server is used, so no real pane is opened.
        // `-sample` shows the sample computer alone.
        let saved = BoardDemo.scenario != nil || Self.debugSample != nil ? [] : Self.debugServers ?? prefs.servers
        let sample = BoardDemo.scenario == nil && (Self.debugSample != nil || prefs.sampleComputer)
        #else
        let saved = prefs.servers
        let sample = prefs.sampleComputer
        #endif
        // The sample computer comes after the saved ones, and only from its flag.
        let configs = saved.filter { !SampleComputer.isSample($0.id) } + (sample ? [SampleComputer.config] : [])
        let old = Dictionary(uniqueKeysWithValues: servers.map { ($0.config.id, $0) })
        for id in old.keys where !configs.contains(where: { $0.id == id }) {
            guard let s = old[id] else { continue }
            if s.isSample {
                // Its connection stops first, then everything the sample runs.
                s.stop()
                sampleRex?.stopAll()
                sampleRex = nil
                continue
            }
            // A server that is gone from the list: its helper's secret must stop working.
            push.serverRemoved(id)
            // Its panes off screen go now; one on screen goes as it leaves it (`TerminalHostPool.keep`).
            palette.pool?.evictParked { $0.server == id }
            stop(s, after: [forward.serverRemoved(s), treeBlocks.serverRemoved(s)].compactMap { $0 })
        }
        servers = configs.map { cfg in
            if let s = old[cfg.id], s.config == cfg { return s }
            old[cfg.id]?.stop()
            if SampleComputer.isSample(cfg.id) { return makeSample() }
            let s = ServerConnection(config: cfg, prefs: prefs, notifier: notifier, push: push, network: network,
                                     deviceID: push.deviceID, log: connectionLog, governor: reconnect)
            helperSetup.attach(s)
            s.forward = forward
            s.treeBlocks = treeBlocks
            s.probePort = { [weak forward, weak s] target in
                guard let forward, let s else { return .unknown }
                return await forward.probe(target, on: s)
            }
            wire(s)
            return s
        }
        results.keep(Set(configs.map(\.id)))
        // The tab on screen went with its computer: pick one as at a launch.
        if let sel = selection, server(sel.serverID) == nil {
            selection = nil
            autoSelect()
        }
        #if DEBUG
        if let kind = Self.simulatedProblem {
            // `-simulateRetrying YES`: hold the Try Again button in its "Trying…" state.
            let trying = UserDefaults.standard.bool(forKey: "simulateRetrying")
            for s in servers {
                s.simulate(kind)
                if trying { s.retrying = true }
            }
            return
        }
        #endif
        // Before the first scene shows, nothing connects (`sceneVisible`).
        guard mayConnect else { return }
        // The list changed while the app runs: nobody waits a turn (that is for a launch).
        staggered?.cancel()
        leadWait?.cancel()
        lead = nil
        laterTurns = []
        waitingToStart = []
        for s in servers { startServer(s) }
        // One that was removed takes its actions with it.
        actionList.changed()
    }

    /// How long a removed computer's connection waits for its clean-ups.
    static let removalLimit: Duration = .seconds(5)

    /// Ends a removed computer's connection for good: at once, or when the clean-ups that need it
    /// are done, `removalLimit` later at most. It is this connection's own end: the same computer
    /// added again meanwhile has another one.
    private func stop(_ s: ServerConnection, after cleanUps: [Task<Void, Never>]) {
        guard !cleanUps.isEmpty else { return s.stop() }
        let limit = Task {
            try? await Task.sleep(for: Self.removalLimit)
            if !Task.isCancelled { s.stop() }
        }
        Task {
            for c in cleanUps { await c.value }
            limit.cancel()
            s.stop()
        }
    }

    /// The sample computer's connection, over the one `SampleRex` it keeps while it is in the
    /// app. No push, no network watch, no connection log and no reconnect budget: it is inside
    /// the app. No ports, file trees or Beacon either: the sample offers none.
    private func makeSample() -> ServerConnection {
        let rex = sampleRex ?? SampleRex()
        sampleRex = rex
        let control = RexControl(sample: rex, client: ServerConnection.client(deviceID: push.deviceID))
        let s = ServerConnection(config: SampleComputer.config, prefs: prefs, notifier: notifier,
                                 deviceID: push.deviceID, control: control)
        wire(s)
        return s
    }

    /// What every computer's connection tells the model, the sample's too.
    private func wire(_ s: ServerConnection) {
        s.agentsKnown = { [weak self, weak s] in
            self?.tidy.request()
            if let s { self?.results.read(s) }
            self?.share.check()
        }
        s.resultRepeated = { [weak self, weak s] block, shown, newest in
            if let s { self?.results.repeated(.init(server: s.id, block: block), shown: shown, newest: newest) }
        }
        s.undoAsked = { [weak self] s, token in
            Task { await self?.undoClose(on: s, token: token) }
        }
        s.waitReported = { [weak self] in
            // As `GlanceWatcher`: a launch in the background writes nothing.
            if let self, self.mayConnect { self.glance.changed(newWaiting: false) }
        }
        s.tunnelShows = { [weak self] in self?.tunnel.shows ?? false }
        s.linkChanged = { [weak self, weak s] in
            self?.checkTunnel()
            if let s { self?.leadReported(s.id, synced: s.synced, failed: s.control.failedNow, dormant: s.control.dormant) }
        }
        // Whatever the user asks of a computer, it does not wait its turn for it.
        s.wanted = { [weak self, weak s] in
            if let s { self?.startNow(s.id) }
        }
        s.firstSynced = { [weak self, weak s] in
            if let s { self?.leadReported(s.id, synced: true, failed: false, dormant: false) }
        }
        // A sync reads the session of the tab on screen first (at a launch, the one viewed last).
        s.shownSession = { [weak self, weak s] in
            guard let self, let sel = self.selection ?? self.prefs.lastSelection, sel.serverID == s?.id else { return nil }
            return sel.sessionID
        }
        s.keymap.actionsRead = { [weak self] in self?.actionList.changed() }
        palette.attach(s)
        s.prompts.onPerform = { [weak self, weak s] request in
            guard let self, let s else { return .unknownAction }
            return self.links.receive(request, place: request.blockID.flatMap { LinkCenter.place($0, on: s) })
        }
    }

    // MARK: Connecting only once a scene shows

    /// True from the first scene phase that shows the app. Until then no server is started.
    @ObservationIgnored private(set) var mayConnect = false
    /// Starts a server's connection. Tests record the calls instead.
    @ObservationIgnored var startServer: @MainActor (ServerConnection) -> Void = { $0.start() }

    /// The servers whose turn to start has not come (`StartStagger`), and the one wait for them.
    @ObservationIgnored private(set) var waitingToStart: Set<UUID> = []
    @ObservationIgnored private var staggered: Task<Void, Never>?
    /// The wait before a turn, in seconds. Tests end it by hand.
    @ObservationIgnored var staggerSleep: @MainActor (Double) async -> Void = {
        try? await Task.sleep(for: .milliseconds(Int(($0 * 1000).rounded())))
    }

    /// Whether the launch is on cellular or a hotspot, asked once when the scene shows; nil
    /// while the path has not been reported. Tests answer for it.
    @ObservationIgnored var launchPathExpensive: @MainActor () -> Bool? = { nil }

    /// Starts every computer that still waits its turn, now: the user asked for something that
    /// may be on any of them (the waiting agent, the palette, a pull to refresh).
    func startAllWaiting() {
        leadWait?.cancel()
        lead = nil
        laterTurns = []
        for id in Array(waitingToStart) { startNow(id) }
    }

    /// The computer the others wait for, until it has settled or a second has passed.
    @ObservationIgnored private var lead: UUID?
    /// The others, in the order they start, once the first has settled.
    @ObservationIgnored private var laterTurns: [StartStagger.Turn] = []
    /// The one wait for the first computer: `StartStagger.lead` at most.
    @ObservationIgnored private var leadWait: Task<Void, Never>?

    /// The launch's starts: the computer of the tab it opens at once, the others when it has
    /// settled or after a second, whichever comes first, one at a time.
    private func startInTurns() {
        // Turns are for a cellular launch only. On Wi-Fi, and when the path has not been
        // reported yet, every computer starts at once, as it always did.
        let first = launchPathExpensive() == true ? (selection ?? prefs.lastSelection)?.serverID : nil
        let plan = StartStagger.plan(servers: servers.map(\.id), first: first, unit: { Double.random(in: 0...1) })
        waitingToStart = Set(plan.later.map(\.id))
        laterTurns = plan.later
        lead = plan.later.isEmpty ? nil : plan.now.first
        // In this same turn, with nothing before it.
        for id in plan.now { if let s = server(id) { startServer(s) } }
        guard lead != nil else { return }
        let sleep = staggerSleep
        leadWait = Task { [weak self] in
            await sleep(StartStagger.lead)
            guard !Task.isCancelled else { return }
            self?.startTheOthers()
        }
    }

    /// The first computer reports where it is. Once it has settled the others start.
    func leadReported(_ id: UUID, synced: Bool, failed: Bool, dormant: Bool) {
        guard id == lead, StartStagger.settled(synced: synced, failed: failed, dormant: dormant) else { return }
        startTheOthers()
    }

    /// The others start now, one at a time: the first has settled, or its second is over.
    private func startTheOthers() {
        guard lead != nil else { return }
        lead = nil
        leadWait?.cancel()
        leadWait = nil
        let turns = laterTurns, sleep = staggerSleep
        laterTurns = []
        staggered = Task { [weak self] in
            for t in turns {
                if t.pause > 0 { await sleep(t.pause) }
                guard !Task.isCancelled, let self else { return }
                // Nothing starts in the background: the return starts whoever still waits.
                if self.inBackground { continue }
                self.startNow(t.id)
            }
        }
    }

    /// Starts a server that waits its turn, now: its turn came, the user opened it, or the app
    /// is back from the background. Nothing for a server that is not waiting.
    func startNow(_ id: UUID) {
        guard waitingToStart.remove(id) != nil, let s = server(id) else { return }
        startServer(s)
    }

    /// The app's scene is on its way to the screen (its first `.inactive` or `.active` phase):
    /// start every server, once. A launch iOS makes in the background, to prewarm the app or
    /// later to hand it a message, has no scene and so never gets here: it opens no connection
    /// to any server, which would otherwise tell each Beacon that the phone is in use.
    func sceneVisible() {
        guard !mayConnect else { return }
        mayConnect = true
        #if DEBUG
        // To check on a simulator when the servers were started: `eventMessage CONTAINS "SCENE_VISIBLE"`.
        NSLog("SCENE_VISIBLE servers=%d", servers.count)
        #endif
        startInTurns()
        compose.load()
        messages.load()
        results.load()
        #if DEBUG
        // `-glanceDemo <scenario>`: a made-up snapshot for the widgets, written once.
        Task { await glance.writeDemo() }
        #endif
    }

    func openSettings(at page: SettingsPage) {
        settingsStart = page
        showSettings = true
    }

    // MARK: The sample computer

    /// The sample computer is in the sidebar.
    var hasSample: Bool { servers.contains { $0.isSample } }

    /// Explore a Sample Computer (the welcome, the checklist, the empty state) and the sample's
    /// pairing code: the guide goes, without ending the first run, the sample computer joins the
    /// app beside any real one, and its active tab shows once it has loaded.
    func exploreSample() {
        guide = nil
        if !prefs.sampleComputer { prefs.sampleComputer = true }
        if !hasSample { rebuildServers() }
        land(on: SampleComputer.config)
    }

    /// Remove, from the sample's menus. No question: the entry brings it back, fresh. The tab on
    /// screen and the tabs remembered that are the sample's go with it.
    func removeSample() {
        if prefs.sampleComputer { prefs.sampleComputer = false }
        if SampleComputer.isSample(selection?.serverID) { selection = nil }
        recentTabs.removeAll { SampleComputer.isSample($0.serverID) }
        rebuildServers()
    }

    // MARK: Adding a server

    /// Saves a server, unless one at the same address is already saved. True when it was saved.
    /// The setup guide, if it is up, goes: the new computer's tab is what comes next.
    @discardableResult
    func addServer(_ config: ServerConfig) -> Bool {
        if let url = ServerConfig.url(from: config.url), PairingCode.existing(url, in: prefs.servers) != nil { return false }
        prefs.servers.append(config)
        rebuildServers()
        closeGuide()
        return true
    }

    /// Checks a scanned address before it is saved. First a plain request that only that address
    /// can answer (`ServerProbe`), then one short control connection that reads who the computer is
    /// (`ServerPreview`). That connection attaches to nothing and carries no device id in its label,
    /// so the server drops it on close and the helper doesn't take it for this iPhone being open.
    func check(_ url: URL) async -> PairingCheck {
        #if DEBUG
        if let kind = Self.simulatedProblem { return .problem(ConnectionProblem(kind: kind, detail: "simulated")) }
        if let fake = Self.simulatedIdentity { return .reachable(fake) }
        #endif
        if let failure = await ServerProbe.check(address: url.absoluteString) {
            if PairingCode.isWebsite(url, status: failure.httpStatus) { return .website }
            return .problem(ConnectionProblem.classify(failure, network: network?.snapshot ?? .unknown))
        }
        let client = ClientInfo(
            name: Brand.appName,
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            label: PushIdentity.previewLabel(deviceName: UIDevice.current.name))
        return .reachable(await ServerPreview.fetch(address: url.absoluteString, client: client))
    }

    #if DEBUG
    /// `-simulateIdentity 'os=linux,account=sam,owner=sam@x.com,viewer=me@x.com,sessions=api|web,count=5,helper=no'`
    /// (testing): a scanned code gets this identity card, with no network.
    static var simulatedIdentity: ServerIdentity? {
        guard let raw = UserDefaults.standard.string(forKey: "simulateIdentity") else { return nil }
        var f: [String: String] = [:]
        for part in raw.split(separator: ",") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { f[kv[0]] = kv[1] }
        }
        let sessions = f["sessions"]?.split(separator: "|").map(String.init) ?? []
        return ServerIdentity(platform: ServerIdentity.Platform(rawValue: f["os"] ?? "") ?? .other, account: f["account"],
                              owner: f["owner"], viewer: f["viewer"], sessionCount: f["count"].flatMap(Int.init) ?? sessions.count,
                              sessions: sessions, hasHelper: f["helper"] != "no")
    }
    #endif

    /// A server was just added: land on its active tab once it has connected and its sessions
    /// are in. One landing at a time; a new one replaces it.
    func land(on config: ServerConfig) {
        landing?.cancel()
        landing = Task { [weak self] in await self?.openWhenReady(config) }
    }

    /// Waits for `config`'s server to be online with a tab to show, then shows it. Ends without
    /// showing anything after `timeout`, when its task is cancelled, or as soon as the person has
    /// opened something themselves; the launch landing on the last tab by itself is no such move
    /// (`autoSelected`). True when it showed the tab.
    @discardableResult
    func openWhenReady(_ config: ServerConfig, timeout: Double = 15, poll: Double = 0.2) async -> Bool {
        let before = selection
        let landings = autoSelects
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !Task.isCancelled,
              selection == before || autoSelects > landings && selection == autoSelected {
            if let s = server(config.id), s.phase == .online, show(config) { return true }
            try? await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000))
        }
        return false
    }

    /// Shows a server's active tab: a saved server that was scanned again, or one just added. A
    /// server that is down is tried now instead. True when a tab was shown.
    @discardableResult
    func show(_ config: ServerConfig) -> Bool {
        guard let s = server(config.id) else { return false }
        guard s.phase == .online else { s.reconnect(); return false }
        for e in s.sessions {
            if let w = s.views[e.id]?.activeWindow {
                openRequest = OpenRequest(selection: Selection(serverID: s.id, sessionID: e.id, windowID: w.id))
                return true
            }
        }
        return false
    }

    /// A new network path is when a down server can come back: retry those now.
    private func networkChanged() {
        if let snap = network?.snapshot { route.report(snap.facts) }
        for s in servers where !s.isSample { s.networkChanged() }
        push.networkChanged()
        checkTunnel()
    }

    // MARK: The tunnel's message

    /// When the app says that the way to the computers, not a computer, is down: the rule and
    /// its ten seconds in front are `TunnelSuspicion`'s; this only asks it and tells the servers.
    @ObservationIgnored private var tunnel = TunnelSuspicion()
    /// Ends the wait `TunnelSuspicion.update` asked for.
    @ObservationIgnored private var tunnelTask: Task<Void, Never>?

    /// Something `TunnelSuspicion` reads may have changed: the breaker, a server's connection,
    /// the network, the app in front or not. The one place that reads the governor for it:
    /// `breakerOpen` and `tunnelHosts`. A connection's facts are as they are after a change by
    /// the time it is told (`RexControl.handleDrop`), so the answer is right in that turn.
    private func checkTunnel() {
        tunnelTask?.cancel()
        tunnelTask = nil
        let was = tunnel.shows
        let suspected = TunnelSuspicion.suspected(breakerOpen: reconnect.breakerOpen,
                                                  pathSatisfied: network?.snapshot.reachable ?? true,
                                                  hosts: reconnect.tunnelHosts)
        let left = tunnel.update(suspected: suspected, foreground: mayConnect && !inBackground,
                                 now: ProcessInfo.processInfo.systemUptime)
        // Each server words its own screen; one that is not offline does nothing.
        if was != tunnel.shows { for s in servers { s.tunnelNoticeChanged() } }
        guard let left else { return }
        tunnelTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((left + 0.05) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.checkTunnel()
        }
    }

    /// The breaker opened: ask Tailscale's own service on this phone whether it answers, and
    /// write the answer in the connection log. For the log only (`TunnelProbe`): nothing on
    /// screen and nothing about reconnecting depends on it. Only with the app in front and a
    /// tailnet address on the phone, where that address is Tailscale's.
    private func probeTunnel() {
        guard let log = connectionLog, !inBackground, network?.snapshot.onPrivateNetwork == true else { return }
        Task.detached(priority: .utility) { await TunnelProbe.record(into: log) }
    }

    #if DEBUG
    /// `-servers 'Name=https://…,Other=https://…'` (testing): use these servers for this run only,
    /// instead of the saved ones.
    static var debugServers: [ServerConfig]? {
        guard let raw = UserDefaults.standard.string(forKey: "servers"), !raw.isEmpty else { return nil }
        return raw.split(separator: ",").compactMap { part in
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { return nil }
            return ServerConfig(id: stableID("debug:" + kv[0]), name: kv[0], url: kv[1])
        }
    }

    /// `-sample <session>/<tab>` (testing, screenshots): the sample computer alone, with no
    /// saved or `-servers` computer, opened at that tab of that session (its first tab when no
    /// tab is named). Nothing is saved, and push is not started.
    static var debugSample: (session: String, tab: String?)? { sample(in: .standard) }

    static func sample(in defaults: UserDefaults) -> (session: String, tab: String?)? {
        guard let raw = defaults.string(forKey: "sample"), !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "/", maxSplits: 1).map(String.init)
        return (parts[0], parts.count > 1 ? parts[1] : nil)
    }

    /// `-simulateOffline <kind>` (testing): every server shows that problem and none connects.
    static var simulatedProblem: ConnectionProblem.Kind? {
        UserDefaults.standard.string(forKey: "simulateOffline").flatMap(ConnectionProblem.Kind.init(rawValue:))
    }
    #endif

    /// The same id for the same host label on every launch: the first 16 bytes of its SHA-256.
    static func stableID(_ label: String) -> UUID {
        let b = Array(SHA256.hash(data: Data(("host:" + label).utf8)))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    func server(_ id: UUID?) -> ServerConnection? { servers.first { $0.id == id } }

    /// The block of every agent waiting for the user, on every server. Reads only `agentKeys`, so a
    /// view that shows it re-renders when an agent starts or stops waiting, not on other metadata.
    var waitingAgentIDs: Set<String> {
        Set(servers.flatMap { $0.agentKeys.filter { $0.state == "blocked" }.map(\.blockID) })
    }

    var current: (server: ServerConnection, view: SessionView, window: WindowInfo)? {
        guard let sel = selection, let s = server(sel.serverID), let v = s.views[sel.sessionID],
              let w = v.window(sel.windowID) else { return nil }
        return (s, v, w)
    }

    /// `byUser`: the user chose this tab. False when the app moves by itself (the tab on screen
    /// closed and the next one shows): that is no tap, and asks no connection for an attempt.
    func select(_ server: ServerConnection, session: String, window: String, block: String? = nil,
                byUser: Bool = true) {
        let tap = Self.isTap(from: selection?.serverID, to: server.id, byUser: byUser)
        if byUser { awake.chose() }
        selection = Selection(serverID: server.id, sessionID: session, windowID: window)
        if let block { focusedPane[window] = block }
        // The sample is no computer the reconnect budget knows.
        reconnect.select(server.isSample ? nil : server.control)
        // A computer the user opens does not wait its turn.
        startNow(server.id)
        if tap { server.opened() }
        lock.whenOpen(.tab) { Task { await server.focusWindow(session, window) } }
    }

    // MARK: Navigate Back and Forward

    /// The tab on screen or the pane shown in it changed. Recorded once, after this turn: a tap
    /// that sets both the tab and its pane is one place, not two.
    private func noteVisit() {
        guard !visitPending else { return }
        visitPending = true
        Task { @MainActor [weak self] in self?.recordVisit() }
    }

    private func recordVisit() {
        visitPending = false
        if let a = arriving {
            guard selection == Selection(serverID: a.serverID, sessionID: a.sessionID, windowID: a.windowID) else { return }
            arriving = nil
        }
        guard let place = currentPlace else { return }
        navHistory.visit(place)
    }

    /// The pane on screen, as the tab shows it.
    var currentPlace: NavPlace? {
        guard let sel = selection, let w = server(sel.serverID)?.views[sel.sessionID]?.window(sel.windowID) else { return nil }
        return NavPlace(serverID: sel.serverID, sessionID: sel.sessionID, windowID: sel.windowID,
                        blockID: ActivePane.of(w, phone: focusedPane[w.id]))
    }

    /// Whether a place can be shown again: its tab is there, and its pane in it and not hidden.
    func canShow(_ p: NavPlace) -> Bool {
        guard let w = server(p.serverID)?.views[p.sessionID]?.window(p.windowID) else { return false }
        guard let b = p.blockID else { return true }
        return w.allBlocks.contains { $0.id == b } && !w.isHidden(b)
    }

    func canNavigate(back: Bool) -> Bool {
        back ? navHistory.canGoBack(where: canShow) : navHistory.canGoForward(where: canShow)
    }

    /// Navigate Back (`client.navigate.back`) or Forward: shows the place as Go to Anything shows
    /// a pane (`openPane`). False when there is nowhere to go.
    @discardableResult
    func navigate(back: Bool) -> Bool {
        // A move of this turn is recorded first, so Back leaves from where the phone is.
        if visitPending { recordVisit() }
        guard let p = back ? navHistory.back(where: canShow) : navHistory.forward(where: canShow),
              let s = server(p.serverID) else { return false }
        arriving = p
        openPane(s, session: p.sessionID, window: p.windowID, block: p.blockID)
        return true
    }

    // MARK: Undo Close

    /// The computer Undo Close asks: the one on screen, else the first online one that can.
    var undoCloseServer: ServerConnection? {
        if let s = current?.server ?? server(selection?.serverID) { return s.canUndoClose ? s : nil }
        return servers.first { $0.canUndoClose }
    }

    /// Undo Close (`session.undo_close` on the Mac, `client.undo_close` on the server): reopens
    /// this phone's newest undoable close on that computer and shows it. The reopened panes have
    /// their old IDs and streams the close ended, so the panes kept for them are let go first. A
    /// session that comes back is attached as a new one: the tab waits for it, 5 s at most.
    func undoClose() async {
        guard let s = undoCloseServer else { return }
        await undoClose(on: s)
    }

    /// Undo on the notice of a close: brings that close back, on its own computer, while it is
    /// still the one the server would undo.
    private func undoClose(on s: ServerConnection, token: CloseUndo.Token) async {
        guard s.isNewestClose(token) else {
            Notice.shared.show("Nothing to undo.")
            return
        }
        await undoClose(on: s)
    }

    private func undoClose(on s: ServerConnection) async {
        guard let place = await s.undoClose() else { return }
        palette.pool?.dropClosedPanes(server: s.id)
        let end = Date().addingTimeInterval(5)
        while !openPane(s, session: place.session, window: place.window, block: place.block), Date() < end {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// A server's views changed. When that took away the tab on screen (its last pane closed, it
    /// was closed, its session ended), shows the next one `CloseNext` picks, in this same turn,
    /// so the empty state never draws in between. Changes elsewhere move nothing.
    private func viewsChanged(on server: ServerConnection, old: [String: SessionView]) {
        if tasks.count > 0 { tasks.viewsChanged(on: server, old: old) }
        guard let sel = selection, sel.serverID == server.id else { return }
        // The tab a launch picked has loaded: where Navigate Back comes back to.
        if navHistory.current == nil { noteVisit() }
        let now = server.views[sel.sessionID]
        guard now?.window(sel.windowID) == nil, let gone = old[sel.sessionID]?.window(sel.windowID) else { return }
        // A sync that couldn't read a session that is still listed: its view comes back.
        if now == nil, server.sessions.contains(where: { $0.id == sel.sessionID }) { return }
        let moved = gone.allBlocks.lazy.compactMap { now?.windowContaining(block: $0.id)?.id }.first
        moveOff(sel, on: server, order: old[sel.sessionID]?.windows.map(\.id) ?? [], movedTo: moved)
    }

    // MARK: Moving a tab to another session

    /// Move to Session (the tab menus, the palette's Move Tab to Session…, a sidebar drop): tab
    /// `wid` of `sid` goes to session `dest` of the same computer, before its tab `before`
    /// (nil: last), its programs running. It becomes the destination's active tab only when it
    /// is the tab on screen, which the app follows there (`tabMoved`), as showing a tab makes it
    /// active; another tab leaves the destination's active tab as it is.
    func moveTab(_ server: ServerConnection, session sid: String, window wid: String, to dest: String,
                 before: String? = nil, haptic: Bool = true) {
        guard server.moveDestinations(from: sid).contains(where: { $0.id == dest }),
              let v = server.views[sid], v.window(wid) != nil else {
            Haptic.bump()
            return
        }
        if haptic { Haptic.tap() }
        let focus = selection == Selection(serverID: server.id, sessionID: sid, windowID: wid)
        Task { await server.transferTab(sid, wid, to: dest, before: before, focus: focus) }
    }

    /// A tab changed sessions on a computer (this iPhone's move or another client's), in the turn
    /// its views show it: its panes keep their terminals under the new session and open their
    /// streams through it, the tab on screen stays on screen, and the places that name it (recent
    /// tabs, Navigate Back) name the new session.
    private func tabMoved(on server: ServerConnection, _ m: TabMoves.Move) {
        palette.pool?.moved(server: server.id, blocks: m.blocks, from: m.from, to: m.to)
        let old = Selection(serverID: server.id, sessionID: m.from, windowID: m.window)
        let new = Selection(serverID: server.id, sessionID: m.to, windowID: m.window)
        navHistory.moved(window: m.window, server: server.id, from: m.from, to: m.to)
        if recentTabs.contains(old) {
            recentTabs = TabHistory.moved(old, to: new, in: recentTabs)
            if !Self.isTestLaunch { saveRecentTabs() }
        }
        if selection == old {
            selection = new
        } else if !Self.isTestLaunch, prefs.lastSelection == old {
            prefs.lastSelection = new
        }
    }

    private func tabMoving(on server: ServerConnection, _ moving: TabMoves.Moving) {
        switch moving {
        case .began(let blocks): palette.pool?.moving(server: server.id, blocks: blocks)
        case .failed(let blocks): palette.pool?.moveFailed(server: server.id, blocks: blocks)
        }
    }

    /// The phone's own Close Tab on the tab on screen: once the server has closed it, the next tab
    /// shows without waiting for the session's view to be read again.
    func closedTab(_ sel: Selection) {
        guard selection == sel, let server = server(sel.serverID),
              let order = server.views[sel.sessionID]?.windows.map(\.id), order.contains(sel.windowID) else { return }
        moveOff(sel, on: server, order: order, movedTo: nil)
    }

    private func moveOff(_ sel: Selection, on server: ServerConnection, order: [String], movedTo: String?) {
        let rule = CloseNext(
            closed: sel, order: order, movedTo: movedTo,
            machines: servers.map { s in
                CloseNext.Machine(id: s.id, online: s === server || s.phase == .online, sessions: s.sessions.compactMap { e in
                    s.views[e.id].map { v in
                        let tabs = v.windows.map(\.id)
                        return CloseNext.Session(id: e.id, windows: s === server && e.id == sel.sessionID ? tabs.filter { $0 != sel.windowID } : tabs,
                                                 active: v.activeWindowID)
                    }
                })
            },
            recent: recentTabs, anySession: !Self.isTestLaunch)
        guard let next = rule.next(), let s = self.server(next.serverID) else { return }
        // The app moves on by itself: not a tap.
        select(s, session: next.sessionID, window: next.windowID, byUser: false)
    }

    /// Whether a selection is a tap for reconnecting (`ServerConnection.opened`): the user
    /// moved to another server. A tab or a pane of the server already selected is not, and
    /// neither is a move the app made itself.
    nonisolated static func isTap(from old: UUID?, to new: UUID, byUser: Bool) -> Bool {
        byUser && old != new
    }

    /// What a computer says about where its panes are, for their drafts; nil until its sessions
    /// have been read on this connection.
    static func draftPlace(_ s: ServerConnection) -> ComposeSlots.Place? {
        guard s.phase == .online, s.synced else { return nil }
        let sessions = Set(s.sessions.map(\.id))
        // A pane that this phone is moving is in no session for a moment.
        return .init(sessions: sessions, whole: sessions.isSubset(of: s.views.keys) && s.transferring.isEmpty) { s.session(holding: $0) }
    }

    /// Back in the foreground: reconnect where needed and resync every server with its real state.
    func foregroundResumed() {
        let fromBackground = inBackground
        let suspended = suspension.ended()
        inBackground = false
        palette.becameActive()
        // The selected server is first in every order the governor keeps.
        reconnect.select(selection.flatMap { sel in servers.first { $0.id == sel.serverID && !$0.isSample } }?.control)
        // Back from the background: whoever still waited a turn starts now. At a launch they
        // keep their turns: `resume` would start them all at once.
        if fromBackground { startAllWaiting() }
        for s in servers where !waitingToStart.contains(s.id) { s.resume(fromBackground: fromBackground, suspended: suspended) }
        forward.becameActive()
        push.becameActive()
        glance.becameActive()
        tidy.becameActive()
        compose.load()
        messages.load()
        share.look(returned: fromBackground)
        checkTunnel()
    }

    /// What a look at a result needs of the panes (`SeenResults.Screen`).
    private func connectResults() {
        results.servers = { [weak self] in self?.servers ?? [] }
        results.screen = .init(
            whenCurrent: { [weak self] pane, body in self?.server(pane.server)?.whenPaneCurrent(pane.block, body) },
            current: { [weak self] pane in
                guard let stream = self?.server(pane.server)?.control.stream(block: pane.block), !stream.isFenced else { return nil }
                return stream.fenceCount
            },
            holds: { [weak self] look in
                guard let self, let server = self.server(look.pane.server),
                      // As last heard: the row may not show it yet.
                      server.currentMeta(look.pane.block)?.result == look.result else { return false }
                return self.awake.inViewNow.contains(look.pane)
                    && self.results.due(in: ResultLooker.panes(self), on: [server]).contains(look)
                    && VisiblePanes.onScreen().contains(look.pane.block)
            })
    }

    /// What the tidier reads of the servers: where each is, and which of its agents wait, once
    /// every agent's state has been read on a live connection.
    private func connectTidy() {
        tidy.servers = { [weak self] in
            (self?.servers ?? []).map { s in
                let known = s.agentsCurrent && s.control.state == .connected
                return NotificationTidy.Server(url: s.config.url, hostName: s.hostName,
                                               waiting: known ? Set(s.agentKeys.filter { $0.state == "blocked" }.map(\.blockID)) : nil,
                                               drafts: self?.compose.unopened(server: s.id),
                                               panes: known ? Set(s.views.values.flatMap(\.windows).flatMap(\.allBlocks).map(\.id)) : nil)
            }
        }
        compose.draftsChanged = { [weak self] in self?.tidy.request() }
    }

    /// Hands the watch's actions to `actions` and tells it how to reach a pane. Only a launch
    /// that writes the real snapshot takes any (`GlanceWriter.Mode.live`): the session with the
    /// watch is opened now, so a message that woke the app in the background is delivered.
    private func connectActions(_ mode: GlanceWriter.Mode) {
        guard case .live(let label) = mode else { return }
        actions.enabled = { true }
        actions.only = { label }
        actions.channel = { [weak self] in self?.actionChannel(to: $0) }
        bridge.answer = { [actions] data in
            // The app may be in the background: the system gives the time to answer.
            let task = BackgroundTask(name: "watch_action") {}
            defer { task.end() }
            return await actions.answer(data)
        }
        // After `init`, off the launch path.
        Task { [bridge] in bridge.listen() }
    }

    /// Enter or Interrupt from an agent's row, for the report its swipe showed (`AgentRowGuard`). Only
    /// over the computer's live connection. Says why when nothing was typed.
    func act(_ kind: WatchAction.Kind, on key: AgentKey, showing report: AgentReport, server: ServerConnection) async {
        let block = key.blockID, serial = server.connectionSerial
        let channel = LiveActionChannel(server) { [weak self, unowned server] in
            AgentRowGuard.refusal(report, block: block, on: server, serial: serial, only: LaunchTab.autoOpen,
                              onScreen: self?.isOnScreen(block, server) ?? false)
        }
        let target = report.target(server: server.id, session: key.sessionID, block: block)
        let answer = await actions.takeFromApp(WatchAction(id: UUID().uuidString, kind: kind, target: target),
                                               working: !report.waits, through: channel)
        if let text = AgentRowGuard.notice(answer, connected: server.control.state == .connected, computer: server.config.name) {
            Notice.shared.show(text, style: .neutral)
        }
    }

    /// A pane on screen shows the block: the tab's active one, or any other its layout draws (a
    /// split, a floating window). A pane that zoom or paging hides is not on screen.
    func isOnScreen(_ block: String, _ server: ServerConnection) -> Bool {
        if palette.pool?.isShown(server: server.id, block: block) == true { return true }
        guard let c = current, c.server === server else { return false }
        return ActivePane.of(c.window, phone: focusedPane[c.window.id]) == block
    }

    /// The way to the pane an action from the watch names. Nil: the server is not one of the
    /// app's. It starts nothing: with the app in front and the server's connection up, that
    /// connection; otherwise (the system woke the app for this) one short connection, labelled
    /// without the device id, as the one that reads who a computer is.
    func actionChannel(to target: WatchAction.Target) -> ActionChannel? {
        guard let server = servers.first(where: { $0.id.uuidString == target.server }) else { return nil }
        // An action for a computer that waits its turn at a launch: it waits no longer. Not in
        // the background, where nothing starts: the short connection below serves there.
        if !inBackground { startNow(server.id) }
        if mayConnect, !inBackground, server.control.state == .connected { return LiveActionChannel(server) }
        // The sample computer: a short connection of its own, inside the app.
        if server.isSample {
            guard let rex = sampleRex else { return nil }
            return OneShotActionChannel(control: RexControl(sample: rex, client: previewClient))
        }
        // A computer that has stopped answering, or a tunnel that looks down: no socket is
        // opened for the action, and it is answered as one that couldn't reach the computer.
        if server.control.dormant || reconnect.breakerOpen { return UnreachableActionChannel() }
        return OneShotActionChannel(address: server.config.url, client: previewClient) { [weak self, weak server] in
            // A server that was replaced meanwhile counts anew.
            guard let server, self?.server(server.id) === server else { return nil }
            return server.control.inputActivity
        }
    }

    /// A short connection's client: labelled without the device id.
    private var previewClient: ClientInfo {
        ClientInfo(
            name: Brand.appName,
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            label: PushIdentity.previewLabel(deviceName: UIDevice.current.name))
    }

    /// Set from the background until the app is active again, so a return from Control Center or
    /// the app switcher's peek isn't taken for a wake.
    @ObservationIgnored private var inBackground = false
    /// How long iOS stops the app while it is in the background (`ReturnRead`).
    @ObservationIgnored private let suspension = SuspensionWatch()

    /// The app went to the background: a connection that drops from now on is waking up when the
    /// app returns, not a problem (`ForegroundWake`).
    func enteredBackground() {
        // First: its background task must begin before anything else is queued.
        forward.enteredBackground()
        palette.enteredBackground()
        inBackground = true
        suspension.began()
        // Before the connections hear of it: from then on nothing is known of their agents.
        let targets = BackgroundTask(name: "share_targets") {}, written = share.write()
        Task {
            await written.value
            targets.end()
        }
        links.clear()
        leftAction()
        tidy.enteredBackground()
        for s in servers { s.enteredBackground() }
        // The seconds in front don't run on through the background.
        checkTunnel()
        // The widgets get what is known now. iOS suspends the app right after, so the write
        // runs inside a background task, and through the same writer as every other write.
        // With the writer off there is nothing to write and no task is taken.
        let task = glance.mode == .off ? nil : BackgroundTask(name: "glance_snapshot") {}
        Task {
            await glance.flush()
            task?.end()
        }
        let drafts = BackgroundTask(name: "drafts") {}
        Task {
            await compose.flush()
            await messages.flush()
            drafts.end()
        }
        let seen = BackgroundTask(name: "seen_results") {}
        Task {
            await results.flush()
            seen.end()
        }
        // The widget has the app's colors, which may have changed.
        let list = actionList.isOn ? BackgroundTask(name: "action_list") {} : nil
        Task {
            await actionList.flush()
            list?.end()
        }
    }

    // MARK: Opening a pane from a push or toast

    /// Opens the pane a push points at. After a cold launch the server may still be connecting, so
    /// this waits up to `timeout` for the session to load. False if it never did.
    @discardableResult
    func open(_ route: PushRoute, timeout: Double = 30) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while true {
            if let s = servers.first(where: { route.matches(serverURL: $0.config.url, hostName: $0.hostName) }),
               openPane(s, session: route.sessionID, window: route.windowID, block: route.blockID, compose: route.compose) {
                return true
            }
            guard Date() < end else { return false }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// Puts a pane on screen: its tab, with the pane shown when only one fits. With no window given,
    /// the tab holding the block. `compose`: with its draft open. False while the session or tab isn't loaded.
    @discardableResult
    func openPane(_ s: ServerConnection, session sid: String, window wid: String?, block bid: String?, compose: Bool = false) -> Bool {
        startNow(s.id)
        // A place named before its tab moved to another session (a notification, a widget, a
        // recent): the tab and its panes keep their IDs, so the session that holds them now.
        var sid = sid
        let here = s.views[sid]
        if wid.flatMap({ here?.window($0) }) == nil, bid.flatMap({ here?.windowContaining(block: $0) }) == nil,
           let moved = wid.flatMap({ s.session(holdingWindow: $0) }) ?? bid.flatMap({ s.session(holding: $0) }) {
            sid = moved
        }
        guard let v = s.views[sid] else { return false }
        let w = v.window(wid) ?? bid.flatMap { v.windowContaining(block: $0) } ?? (wid == nil && bid == nil ? v.activeWindow : nil)
        guard let w else { return false }
        let pane = w.allBlocks.contains { $0.id == bid } ? bid : nil
        if let pane { focusedPane[w.id] = pane }
        openRequest = OpenRequest(selection: Selection(serverID: s.id, sessionID: sid, windowID: w.id))
        if let pane {
            // Both in one: the newest that waits takes the place of all of an older one.
            lock.whenOpen(.pane) { [weak self] in
                Task { await s.focus(sid, block: pane) }
                if compose { self?.compose.open(.init(server: s.id, session: sid, block: pane)) }
            }
        }
        return true
    }

    // MARK: Links (controls)

    /// A `rexduo:` link from a control or a widget: `DeepLink` lists them, `PaneLink` is the one
    /// that names a pane, and `ActionLink` the one that asks about an action. Links only
    /// navigate, and a URL of another scheme does nothing. A link that arrives before the app's
    /// first screen is up waits for `releaseLinks()`, as a tapped push waits in `AppDelegate`.
    func openLink(_ url: URL) {
        let link: Link
        if let pane = PaneLink(url) {
            link = .pane(pane)
        } else if let action = ActionLink(url) {
            link = .action(action)
        } else if let plain = DeepLink(url) {
            link = .plain(plain)
        } else {
            return
        }
        #if DEBUG
        // To check on a simulator that a link reached the app: `eventMessage CONTAINS "OPEN_LINK"`.
        NSLog("OPEN_LINK %@ %@", link.name, linksReleased ? "run" : "queued")
        #endif
        // What the link asks for does not wait a turn at a launch: its computer starts now, or
        // every one for a link to whoever waits.
        switch link {
        case .pane(let pane): if let id = UUID(uuidString: pane.server) { startNow(id) }
        case .action(let action): if let id = UUID(uuidString: action.server) { startNow(id) }
        case .plain(.waiting): startAllWaiting()
        case .plain(.sample): startNow(SampleComputer.id)
        case .plain: break
        }
        guard linksReleased else {
            // `open` asks for nothing, so it never replaces a link that is waiting.
            if link != .plain(.open) { pendingLink = link }
            return
        }
        run(link)
    }

    /// A link the app takes.
    enum Link: Equatable {
        case plain(DeepLink)
        case pane(PaneLink)
        case action(ActionLink)

        var name: String {
            switch self {
            case .plain(let l): l.rawValue
            case .pane: PaneLink.host
            case .action: ActionLink.host
            }
        }
    }

    /// The app's first screen is up (`AppDelegate.attach`): run the link that waited, if any.
    func releaseLinks() {
        linksReleased = true
        guard let link = pendingLink else { return }
        pendingLink = nil
        run(link)
    }

    private func run(_ link: Link) {
        // Adding a computer asks something of the person, who is not known yet under the lock.
        if lock.hides, link == .plain(.pair) || link == .plain(.sample) {
            return lock.whenOpen(.link) { [weak self] in self?.run(link) }
        }
        switch link {
        case .plain(.open):
            // The app is in front, which is all it asks. The tab, a sheet and the agent board stay.
            break
        case .plain(.pair):
            // Only onto the bare app: a sheet or a cover that is up stays, and the link is dropped.
            guard !showSettings, !showPairing, !agentsShown, portsShown == nil, newTask == nil, runAction == nil, helperSetup.active == nil else { return }
            pairingStart = nil
            showPairing = true
            // Straight to pairing: the guide steps aside for this run (a cancel lands on the
            // empty state), and adding the computer ends the first run (`Prefs.servers`).
            guide = nil
        case .plain(.sample):
            // Already in the app: its tab. A sheet that is up is put away with the tab's request.
            if hasSample { return exploreSample() }
            // The card a scan of the code in the app gives, so adding it stays the person's tap,
            // with the same rule for what is up as `pair`.
            guard !showSettings, !showPairing, !agentsShown, portsShown == nil, newTask == nil, runAction == nil, helperSetup.active == nil else { return }
            prepareSamplePairing()
            showPairing = true
            guide = nil
        case .action(let action):
            // The card names a computer and an action, and has a button that runs it.
            lock.whenOpen(.link) { [weak self] in self?.openAction(action) }
        case .pane(let pane):
            // One link at a time; a new one replaces it.
            jump?.cancel()
            jump = Task { [weak self] in
                guard let self else { return }
                let step = await self.openPane(link: pane)
                #if DEBUG
                NSLog("OPEN_PANE %@", String(describing: step))
                #else
                _ = step
                #endif
            }
        case .plain(.waiting):
            // One jump at a time; a new one replaces it.
            jump?.cancel()
            jump = Task { [weak self] in
                guard let self else { return }
                let step = await self.openWaiting()
                #if DEBUG
                NSLog("OPEN_WAITING %@", String(describing: step))
                #else
                _ = step
                #endif
            }
        }
    }

    @ObservationIgnored private var linksReleased = false
    @ObservationIgnored private var pendingLink: Link?
    @ObservationIgnored private var jump: Task<Void, Never>?
    /// The tab `autoSelect()` last put on screen, and how many times it has put one there. A
    /// wait that gives up when the person opens something tells the two apart by them: only a
    /// landing made after the link arrived excuses a changed tab. An older one doesn't, or a tap
    /// on that same tab during the wait would pass for the launch's own move.
    @ObservationIgnored private(set) var autoSelected: Selection? {
        didSet { autoSelects += 1 }
    }
    @ObservationIgnored private var autoSelects = 0
    /// When the phone first saw each waiting agent, by block. Tests pass their own.
    @ObservationIgnored var firstSeenWaiting: @MainActor () -> [String: Date] = { PhoneState.shared.waitingSince }

    /// Opens the agent that has waited longest, on any server, as a tapped push for it would: its
    /// pane is focused on the server and its tab is requested, which puts sheets and the agent
    /// board away. After a cold launch the servers are still syncing, so this waits for them;
    /// `OpenWaiting` holds the rules. With nobody waiting, no servers, or the wait run out, it
    /// does nothing at all: no notice and no haptic, unlike the pill and the shortcut.
    /// Returns the step that ended the wait.
    @discardableResult
    func openWaiting(clock: OpenWaiting.Clock = .system, poll: TimeInterval = 0.1) async -> OpenWaiting.Step {
        startAllWaiting()
        var wait = OpenWaiting(began: clock.now(), arrived: Date(), before: selection)
        let landings = autoSelects
        while true {
            let since = firstSeenWaiting()
            // `agentKeys` is exact when a server turns current (`agentsWereRead`) and follows
            // the states a turn behind after that, as it does for the waiting pill.
            let waiting = servers.map { s in
                s.agentsCurrent ? s.agentKeys.filter { $0.state == "blocked" && Self.mayJump(to: $0, on: s) } : []
            }
            let states = servers.indices.map { i in
                OpenWaiting.Server(known: servers[i].agentsCurrent, problem: servers[i].phase.problem != nil,
                                   waiting: waiting[i].map { OpenWaiting.Waiter(block: $0.blockID, since: since[$0.blockID]) })
            }
            let step = wait.step(servers: states, now: clock.now(), selection: selection,
                                 autoSelected: autoSelects > landings ? autoSelected : nil)
            switch step {
            case .wait:
                await clock.sleep(poll)
                if Task.isCancelled { return .nothing(.replaced) }
            case .open(let target):
                // No suspension since the lists were read, so the target is still in them.
                guard let key = waiting[target.server].first(where: { $0.blockID == target.block }) else {
                    return .nothing(.noneWaiting)
                }
                openRequest = OpenRequest(selection: Waiting.prepare(self, Waiting.Item(server: servers[target.server], key: key)))
                return step
            case .nothing:
                return step
            }
        }
    }

    /// In a test launch (`-autoOpen <label>`) a link and Next Agent jump only to agents in the session with that
    /// label, so a test never opens, focuses or resizes a pane in anyone's real session.
    static func mayJump(to key: AgentKey, on server: ServerConnection) -> Bool {
        mayOpen(session: key.sessionID, on: server)
    }

    private static func mayOpen(session: String, on server: ServerConnection) -> Bool {
        guard let label = LaunchTab.autoOpen else { return true }
        return server.sessions.contains { $0.id == session && $0.label == label }
    }

    /// Opens the pane a widget's row names, as a tapped push for it would: its pane is focused
    /// on the server and its tab is requested, which puts sheets and the agent board away.
    /// `OpenPaneLink` holds the rules: the server must be one of the app's, by id, and the pane
    /// one the app has loaded or one the snapshot lists as waiting, for which this waits until
    /// its session has loaded. Anything else does nothing. Returns the step that ended it.
    @discardableResult
    func openPane(link: PaneLink, clock: OpenWaiting.Clock = .system, poll: TimeInterval = 0.1) async -> OpenPaneLink.Step {
        if let id = UUID(uuidString: link.server) { startNow(id) }
        let wait = OpenPaneLink(began: clock.now(), before: selection)
        let landings = autoSelects
        // Read once: what the widget showed when it was tapped.
        let listed = await glance.current()?.machines.first { $0.id == link.server }?.waiting
            .contains { $0.block == link.block && $0.session == link.session } ?? false
        while true {
            let server = servers.first { $0.id.uuidString == link.server }
            // The session that holds the pane now: its tab may have moved since the snapshot.
            let session = server.flatMap { $0.session(holding: link.block) } ?? link.session
            let view = server?.views[session]
            let loaded = server.map { s in
                Self.mayOpen(session: session, on: s) && view?.windowContaining(block: link.block) != nil
            } ?? false
            let step = wait.step(OpenPaneLink.World(serverKnown: server != nil, loaded: loaded, inSnapshot: listed),
                                 now: clock.now(), selection: selection, autoSelected: autoSelects > landings ? autoSelected : nil)
            switch step {
            case .wait:
                await clock.sleep(poll)
                if Task.isCancelled { return .nothing(.replaced) }
            case .open:
                // The tab that holds the pane now, whatever tab the link named.
                guard let server, openPane(server, session: session, window: nil, block: link.block) else {
                    return .nothing(.unknownPane)
                }
                return step
            case .nothing:
                return step
            }
        }
    }

    /// `-autoOpen <session label>` launch argument (testing): open that session's first tab.
    /// `-sample <session>/<tab>`: that tab of the sample computer.
    func autoOpenTarget() -> Selection? {
        #if DEBUG
        if let target = Self.debugSample {
            guard let s = server(SampleComputer.id), let e = s.sessions.first(where: { $0.label == target.session }),
                  let v = s.views[e.id],
                  let w = target.tab.map({ tab in v.windows.first { $0.label == tab } }) ?? v.windows.first else { return nil }
            return Selection(serverID: s.id, sessionID: e.id, windowID: w.id)
        }
        #endif
        guard let label = LaunchTab.autoOpen else { return nil }
        for s in servers {
            for e in s.sessions where e.label == label {
                if let w = s.views[e.id]?.windows.first {
                    return Selection(serverID: s.id, sessionID: e.id, windowID: w.id)
                }
            }
        }
        return nil
    }

    /// Picks something to show on launch.
    func autoSelect() {
        if let t = autoOpenTarget() {
            autoSelected = t
            if selection != t { selection = t }
            return
        }
        #if DEBUG
        // `-sample` restores no saved tab: only its own shows.
        if Self.debugSample != nil { return }
        #endif
        // A test launch opens only the session `-autoOpen` names, never a real one by itself.
        guard LaunchTab.picksOnItsOwn(autoOpen: LaunchTab.autoOpen,
                                      arguments: UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain))
        else { return }
        guard selection == nil else { return }
        // The tab viewed last, else the top tab nearest it (`LaunchTab`).
        guard case .show(let sel) = launchTab.pick() else { return }
        autoSelected = sel
        selection = sel
    }

    /// What `autoSelect()` decides from: the tab viewed last and what each server has synced.
    var launchTab: LaunchTab {
        LaunchTab(last: prefs.lastSelection, machines: servers.map { s in
            LaunchTab.Machine(id: s.id, state: s.synced ? .synced : s.showsOffline ? .down : .waiting,
                              sessions: s.sessions.compactMap { e in
                                  s.views[e.id].map { CloseNext.Session(id: e.id, windows: $0.windows.map(\.id), active: $0.activeWindowID) }
                              })
        })
    }

    /// What the root watches to run `autoSelect()` again: each server's tabs and, until a tab is
    /// on screen, whether it has synced or is down. With a tab on screen it reads no phase.
    var autoSelectInputs: [AutoSelectInput] {
        let launching = selection == nil
        return servers.map { s in
            AutoSelectInput(views: s.views.count, synced: launching && s.synced, down: launching && s.showsOffline)
        }
    }

    struct AutoSelectInput: Equatable {
        var views: Int
        var synced: Bool
        var down: Bool
    }

    /// A cold launch with a tab to show, in sidebar mode: the first root starts with a narrow
    /// window's drawer closed (`SidebarState.launchHold`). Decided once, from saved state, when
    /// the model is made, before anything is drawn; the first root takes it (`launchHoldTaken`),
    /// so a window made later, a scene the system rebuilt, starts as before.
    @ObservationIgnored var launchHold = false

    func launchHoldTaken() { launchHold = false }

    /// Whether a launch has a tab to show: the `-autoOpen` session's with a server, else the tab
    /// viewed last, on a computer still added. With nothing (no computers, the first run), no.
    static func launchHasTab(last: Selection?, servers: [UUID], autoOpen: Bool) -> Bool {
        if autoOpen { return !servers.isEmpty }
        // The sample's tabs are never remembered, but alone it always has one to show.
        if servers == [SampleComputer.id] { return true }
        guard let last else { return false }
        return servers.contains(last.serverID)
    }
}
