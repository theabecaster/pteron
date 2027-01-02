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
    /// The window of the last plain notice.
    @ObservationIgnored private var plainWindow: ObjectIdentifier?
    /// It was shown for that window (a question's), not for the one that was in use.
    @ObservationIgnored private var plainStays = false
    /// The window of the transfer's progress, up or held, and of the job.
    @ObservationIgnored private var progressWindow: ObjectIdentifier?
    @ObservationIgnored private var jobWindow: ObjectIdentifier?
    /// The window in use while there are several, where what is shown with no window named goes.
    /// Nil with one window (`AppWindows`).
    @ObservationIgnored var place: (@MainActor () -> WindowModel?)?
    private var used: ObjectIdentifier? { place?().map { ObjectIdentifier($0) } }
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
        /// The window its sheet is in, when it said so.
        fileprivate var window: ObjectIdentifier?
    }
    /// The one window that shows the notice; nil for any. A question's is only where it is answered.
    private(set) var window: ObjectIdentifier?
    /// The sheets that host the notice, oldest first. Only the newest draws it; with none, the
    /// app's screen does.
    private(set) var hosts: [Host] = []
    @ObservationIgnored private var nextHost = 0
    /// Jobs waiting for the lane, oldest first.
    @ObservationIgnored private var laneWaiters: [(id: Int, resume: CheckedContinuation<Bool, Never>)] = []

    func show(_ text: String, style: Style = .error, action: Action? = nil, in place: WindowModel? = nil) {
        // One that has closed shows nothing: the window in use does.
        let place = place.flatMap { $0.closed ? nil : $0 }
        slot = .plain(text, style, action)
        plainWindow = place.map { ObjectIdentifier($0) } ?? used
        plainStays = place != nil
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
        // The next report of the same transfer stays where it is.
        switch slot {
        case .plain where heldProgress != nil, .progress: break
        default: progressWindow = used
        }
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
    func claimHost(in window: WindowModel? = nil) -> Host {
        nextHost += 1
        let h = Host(raw: nextHost, window: window.map { ObjectIdentifier($0) })
        hosts.append(h)
        return h
    }

    /// The sheet went: the host under it, or the app's screen, draws the notice again.
    func releaseHost(_ h: Host) {
        hosts.removeAll { $0 == h }
    }

    /// Whether the banner of `host` draws the notice; nil is the app's screen. Exactly one does in
    /// each window that shows it: a notice of one window looks past the sheets of the others.
    func draws(in host: Host?, of place: WindowModel? = nil) -> Bool {
        guard let window else { return host == hosts.last }
        guard let place, ObjectIdentifier(place) == window else { return false }
        return host == hosts.last { $0.window == nil || $0.window == window }
    }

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
        jobWindow = used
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
        jobWindow = used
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

    /// A second window came (`old` nil), or `old` closed or left the screen: what it showed goes on in
    /// `now`. A question's notice stays with its window while there is one.
    func moved(from old: WindowModel?, to now: WindowModel, closed: Bool = false, last: Bool = false) {
        let from = old.map { ObjectIdentifier($0) }, to = last ? nil : ObjectIdentifier(now)
        if plainWindow == from || last, !plainStays || closed { plainWindow = to }
        if progressWindow == from || last { progressWindow = to }
        if jobWindow == from || last { jobWindow = to }
        render()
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
        let place: ObjectIdentifier? = switch slot {
        case .plain: plainWindow
        case .progress: progressWindow
        case .empty: next == nil ? nil : jobWindow
        }
        if window != place { window = place }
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
/// Senders call `WindowModel.perform(_:)`; the visible WindowScreen/RootView executes them.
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
    /// Another window of the app beside this one, empty of this one's tab (`client.window.new`) or
    /// with it (`client.tab.move_to_new_window`).
    case newWindow, moveTabToNewWindow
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
    /// The app's windows. The first is made in `init`, before any scene, because a launch in the
    /// background needs it too; the first root takes it.
    @ObservationIgnored let windowList = AppWindows()
    var windows: [WindowModel] { windowList.all }
    /// The window in use: its tab, its palette and its sheets.
    var front: WindowModel { windowList.front }
    /// The window whose install sheet is up, as it was asked for there.
    private weak var askedSetup: WindowModel?
    var setupWindow: WindowModel { windows.first { $0 === askedSetup } ?? front }
    /// Hands each question a server asks to one window.
    @ObservationIgnored private(set) lazy var questions = Questions(app: self)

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
                s.savedTabs = { [weak self] s in
                    (self?.windows ?? []).compactMap { $0.saved?.tab.selection }.filter { $0.serverID == s.id }
                }
                s.opensWindows = front.offersNewWindow
                s.shownTabs = { [weak self, weak s] in
                    (self?.windows ?? []).compactMap { w in
                        guard let sel = w.selection, sel.serverID == s?.id else { return nil }
                        return (sel.sessionID, sel.windowID)
                    }
                }
            }
        }
    }
    /// A window shows this tab now. Remembered, so the next launch opens it again; not in a test
    /// launch (`-autoOpen`), whose throwaway session must not replace the tab the owner had open.
    func showed(_ selection: Selection, in window: WindowModel) {
        recentTabs = TabHistory.visiting(selection, recentTabs)
        pool.goesToTab()
        shareListMayHaveChanged()
        if !window.later { launchLeads(to: selection.serverID) }
        guard !Self.isTestLaunch else { return }
        // The sample computer's tabs are never remembered: its content starts fresh.
        if !SampleComputer.isSample(selection.serverID) {
            if window === front { prefs.lastSelection = selection }
            keepTab(of: window)
        }
        saveRecentTabs()
    }
    /// Saves the tabs viewed, without the sample computer's.
    private func saveRecentTabs() {
        prefs.recentTabs = recentTabs.filter { !SampleComputer.isSample($0.serverID) }
    }
    /// The tabs viewed, newest first, for what to show when the one on screen closes. Saved
    /// across launches, except in a test launch, which starts empty and keeps only what it opened.
    @ObservationIgnored private(set) var recentTabs: [Selection] = []
    /// `-autoOpen`, or `-secondWindow` or `-sample` in a Debug build.
    static let isTestLaunch: Bool = {
        if LaunchTab.autoOpen != nil { return true }
        #if DEBUG
        if SecondWindow.argument != nil { return true }
        if debugSample != nil { return true }
        #endif
        return false
    }()
    /// The pane shown when only one pane fits (compact width), per window.
    var focusedPane: [String: String] = [:] {
        didSet {
            for w in windows {
                w.noteVisit()
                w.launchLive.look()
            }
            awake.chose()
        }
    }

    /// Keeps the screen on: the one owner of the idle timer. Tests put their own.
    @ObservationIgnored var awake = ScreenAwake()
    /// The windows whose agent board keeps it on.
    @ObservationIgnored var awakeBoards: Set<ObjectIdentifier> = []
    /// The latest card, and every earlier one whose run goes on.
    @ObservationIgnored var actionCards: [RunActionModel] = []
    /// How runs without a card ended while the app was not in front, to be said there.
    @ObservationIgnored var actionNews: [RunActionModel.Outcome] = []
    /// Whether the app is active. Tests put their own.
    @ObservationIgnored var appActive: @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }
    /// Writes the list of actions a control can be given.
    @ObservationIgnored let actionList: ActionListWriter
    @ObservationIgnored private var landing: Task<Void, Never>?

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
    /// Gives the person's answers to the agents that asked, from the sheet and a notification's buttons.
    @ObservationIgnored let choiceAnswers = ChoiceAnswers()
    /// The computers this phone approves root commands for.
    @ObservationIgnored let root: RootCenter
    @ObservationIgnored var rootsWaiting = RootsWaiting()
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
    /// The panes' terminals, one host for each pane, whatever root shows it.
    @ObservationIgnored let pool: TerminalHostPool
    @ObservationIgnored let fonts: TerminalFonts
    /// Loads the tabs of the open session before they are opened. Nil in an app that connects to nothing.
    @ObservationIgnored private(set) var ahead: TabsAhead?
    /// The messages sent to agents, to use again.
    @ObservationIgnored let messages: RecentMessages
    /// What other apps share to an agent, on its way to the agent's draft.
    @ObservationIgnored let share: ShareIntake
    /// The finished and failed agents the person has looked at.
    @ObservationIgnored let results: SeenResults
    /// The tab last on screen, on disk for the next launch (docs/architecture.md, Last tab).
    @ObservationIgnored let lastTab: LastTabFile
    /// What a row of each machine's ports list does: open, copy its link, show its pane, stop.
    @ObservationIgnored private(set) lazy var ports = PortActions(model: self)
    /// Links that programs in a pane ask to open, each a short notice with Open.
    @ObservationIgnored private(set) lazy var links = makeLinks()
    /// The sample computer's world, one for as long as the sample is in the app
    /// (`SampleComputer`); nil otherwise.
    @ObservationIgnored private(set) var sampleRex: SampleRex?
    /// This phone's key and what it knows of computers it reaches over SSH.
    @ObservationIgnored let ssh: SSHAccess

    /// `connect: false` builds no servers (unit tests and the test host). With `connect`, the
    /// servers are built here and none is started: `sceneVisible()` starts them. `glance`: the
    /// snapshot's writer; without one, a writer that is on only in the app's own launches.
    /// `log`: the connection log (`ConnectionDiagnostics`); nil records nothing. `files`: what a
    /// launch of the person's own keeps on disk. `lock`, `fonts`, `ssh`: a test's own.
    init(prefs: Prefs, connect: Bool = true, glance: GlanceWriter? = nil, log: ConnectionLog? = nil, files: LaunchFiles = LaunchFiles(),
         lock: AppLock? = nil, fonts: TerminalFonts? = nil, ssh: SSHAccess? = nil) {
        self.prefs = prefs
        self.ssh = ssh ?? SSHAccess()
        self.fonts = fonts ?? TerminalFonts(prefs: prefs)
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
        pool = TerminalHostPool(composeSlots: compose.slots)
        messages = RecentMessages(store: kept ? MessageStore(folder: files.drafts) : nil)
        share = ShareIntake(files: kept ? ShareFiles { ShareBox.shared() } : nil, compose: compose)
        results = SeenResults(store: kept ? SeenResultsStore(file: files.results) : nil)
        lastTab = LastTabFile(store: kept ? LastTabStore(folder: files.lastTab) : nil)
        actionList = ActionListWriter(store: kept ? files.actions : nil, reload: GlanceReload.actions)
        // One fetcher for the release list: the installs use it, and so does the one check that
        // tells every computer's row which Beacon version is the latest.
        let fetcher = HelperReleaseFetcher.standard()
        push = PushRegistrar(prefs: prefs, deviceID: PushIdentity.deviceID(vendorID: UIDevice.current.identifierForVendor),
                             release: ReleaseCheck(fetcher: fetcher))
        helperSetup = HelperSetupCenter(push: push, prefs: prefs, fetcher: fetcher)
        root = RootCenter(pairings: RootPairings(file: kept ? files.root : nil), keys: .device) { [push] in await push.rootMessage($0, $1, mayLeave: $2) }
        push.isRootPaired = { [root] in root.pairings[$0] != nil }
        network = connect ? NetworkWatch(log: log) : nil
        windowList.begin(self)
        // The sample computer has no Beacon and never registers for push.
        push.servers = { [weak self] in self?.servers.filter { !$0.isSample } ?? [] }
        push.setup = helperSetup
        // An install's sheet takes the screen once Settings has closed.
        push.presentSetup = { [weak self] id, kind in
            self?.askedSetup = self?.front
            self?.helperSetup.request(id, kind: kind)
            self?.front.showSettings = false
        }
        push.showSetup = { [weak self] id, details in
            self?.askedSetup = self?.front
            self?.helperSetup.show(id, details: details)
            self?.front.showSettings = false
        }
        helperSetup.servers = { [weak self] in self?.servers.filter { !$0.isSample } ?? [] }
        helperSetup.sheetIsUp = { [weak self] in self?.setupWindow.sheetUp == true }
        helperSetup.shownSession = { [weak self] server in
            guard let self else { return nil }
            if let sel = self.front.selection, sel.serverID == server.id { return sel.sessionID }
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
        compose.pool = pool
        pool.isSelected = { [weak self] key in
            guard let self, let tab = self.server(key.server)?.views[key.session]?.windowContaining(block: key.block)?.id else { return nil }
            return self.windows.contains { $0.selection == Selection(serverID: key.server, sessionID: key.session, windowID: tab) }
        }
        compose.owe = { [weak self] key in
            guard let self else { return }
            // The window that shows the pane, or was just asked to.
            let shows = self.windows.first { $0.holdsTab && $0.selected?.window.block(key.block) != nil }
            (shows ?? self.front).panes?.owe(key, quiet: false)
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
        if connect {
            ahead = TabsAhead(model: self)
            rebuildServers()
        }
        if connect, prefs.navigation == .sidebar {
            front.launchHold = Self.launchHasTab(last: prefs.lastSelection, servers: servers.map(\.id), autoOpen: Self.isTestLaunch)
        }
        // Read once, here: an existing user pays one saved flag at launch.
        if connect { front.guide = FirstRun.start(done: prefs.onboardingDone, servers: servers.count) }
        #if DEBUG
        // `-settings <page>` (testing): open Settings at launch, at that page.
        if connect, SettingsPage.debugLaunch != nil { front.showSettings = true }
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
            // At once: the connection may stay for its clean-ups.
            s.control.opensTab = false
            if s.isSample {
                // Its connection stops first, then everything the sample runs.
                s.stop()
                sampleRex?.stopAll()
                sampleRex = nil
                continue
            }
            // A server that is gone from the list: its helper's secret must stop working.
            let goodbye = push.serverRemoved(id, leaving: OneShotHelper(id, control: s.control))
            root.serverRemoved(id)
            // Its panes off screen go now; one on screen goes as it leaves it (`TerminalHostPool.keep`).
            pool.evictParked { $0.server == id }
            stop(s, after: [goodbye, forward.serverRemoved(s), treeBlocks.serverRemoved(s)].compactMap { $0 })
            if s.config.ssh != nil { forgetUnsavedSSH() }
        }
        servers = configs.map { cfg in
            if let s = old[cfg.id], s.config == cfg { return s }
            old[cfg.id]?.stop()
            if SampleComputer.isSample(cfg.id) { return makeSample() }
            let s = ServerConnection(config: cfg, prefs: prefs, notifier: notifier, push: push, network: network,
                                     deviceID: push.deviceID, log: connectionLog, governor: reconnect,
                                     control: makeControl(cfg, client: ServerConnection.client(deviceID: push.deviceID), governor: reconnect))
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
        if old.contains(where: { id, s in !s.isSample && server(id)?.config.url != s.config.url }) { lastTab.keep(servers) }
        // The tab on screen went with its computer: pick one as at a launch.
        for w in windows {
            guard let sel = w.selection, server(sel.serverID) == nil else { continue }
            w.selection = nil
            w.autoSelect()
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
            guard let self, let sel = self.front.selection ?? self.prefs.lastSelection, sel.serverID == s?.id else { return nil }
            return sel.sessionID
        }
        s.loadsAhead = { [weak self, weak s] in s.flatMap { self?.ahead?.wantsLink(of: $0) } ?? false }
        s.control.inputActivity.onTyped = { [weak self, weak s] in
            if let s { self?.ahead?.typed(on: s) }
        }
        s.control.inputActivity.onIdle = { [weak self] in self?.ahead?.typedIsOver() }
        s.savedSessions = { [weak self, weak s] in s.flatMap { self?.lastTab.sessions(of: $0).map(\.id) } ?? [] }
        s.keymap.actionsRead = { [weak self] in self?.actionList.changed() }
        questions.attach(s)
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

    /// The user went for something that may be on any computer (the waiting agent, the palette, a list
    /// of agents): none waits its turn, and none keeps its reads behind the panes on screen.
    func readEverythingNow() {
        startAllWaiting()
        for s in servers { s.readNow() }
    }

    /// Starts every computer that still waits its turn, now: `readEverythingNow`, a pull to refresh,
    /// or a return from the background.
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
        let first = launchPathExpensive() == true ? (front.selection ?? prefs.lastSelection)?.serverID : nil
        let plan = StartStagger.plan(servers: servers.map(\.id), first: first, unit: { Double.random(in: 0...1) })
        waitingToStart = Set(plan.later.map(\.id))
        laterTurns = plan.later
        lead = plan.later.isEmpty ? nil : plan.now.first
        if let id = Self.launchComputer(last: front.selection ?? front.ownTab ?? prefs.lastSelection, servers: servers.map(\.id),
                                        autoOpen: Self.isTestLaunch) {
            server(id)?.control.opensTab = true
        }
        if let pendingLink { launchFollows(pendingLink) }
        if let launchRoute { launchFollows(launchRoute) }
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

    /// The launch shows a tab of `id`'s computer, or, with nil, none or one that isn't known yet: a data socket is
    /// opened ahead for no other computer any more, and one that is held is closed (`RexControl.opensTab`).
    func launchLeads(to id: UUID?) {
        if let id, server(id) == nil { return }
        for s in servers where s.id != id { s.control.opensTab = false }
    }

    /// Where a link leads the launch. The app alone and an action's question leave it its tab.
    private func launchFollows(_ link: Link) {
        switch link {
        case .pane(let pane): launchLeads(to: UUID(uuidString: pane.server))
        case .plain(.waiting), .plain(.pair), .plain(.sample): launchLeads(to: nil)
        case .plain(.open), .action: break
        }
    }

    /// The same for a tapped notification. One that started the app comes before the servers start, and its pane
    /// opens only once the app is on screen (`AppDelegate.attach`).
    func launchFollows(_ route: PushRoute) {
        launchRoute = route
        if let s = source(of: route) { launchLeads(to: s.id) }
    }
    @ObservationIgnored private var launchRoute: PushRoute?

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
        LinkMarks.process()  // PERF
        LinkMarks.mark("scene"); LinkMarks.turnEnds()  // PERF
        #if DEBUG
        // To check on a simulator when the servers were started: `eventMessage CONTAINS "SCENE_VISIBLE"`.
        NSLog("SCENE_VISIBLE servers=%d", servers.count)
        #endif
        startInTurns()
        lastTab.load(for: front, servers)
        fonts.appInFront()
        compose.load()
        messages.load()
        results.load()
        #if DEBUG
        // `-glanceDemo <scenario>`: a made-up snapshot for the widgets, written once.
        Task { await glance.writeDemo() }
        #endif
    }

    // MARK: The sample computer

    /// The sample computer is in the sidebar.
    var hasSample: Bool { servers.contains { $0.isSample } }

    /// Explore a Sample Computer (the welcome, the checklist, the empty state) and the sample's
    /// pairing code: the guide goes, without ending the first run, the sample computer joins the
    /// app beside any real one, and its active tab shows once it has loaded.
    func exploreSample(in window: WindowModel? = nil) {
        for w in windows { w.guide = nil }
        if !prefs.sampleComputer { prefs.sampleComputer = true }
        if !hasSample { rebuildServers() }
        land(on: SampleComputer.config, in: window)
    }

    /// Remove, from the sample's menus. No question: the entry brings it back, fresh. The tab on
    /// screen and the tabs remembered that are the sample's go with it.
    func removeSample() {
        if prefs.sampleComputer { prefs.sampleComputer = false }
        for w in windows where SampleComputer.isSample(w.selection?.serverID) { w.selection = nil }
        recentTabs.removeAll { SampleComputer.isSample($0.serverID) }
        rebuildServers()
    }

    // MARK: Adding a server

    /// Saves a server, unless one at the same address is already saved. True when it was saved.
    /// The setup guide, if it is up, goes: the new computer's tab is what comes next.
    @discardableResult
    func addServer(_ config: ServerConfig) -> Bool {
        if let url = config.address, PairingCode.existing(url, in: prefs.servers) != nil { return false }
        prefs.servers.append(config)
        rebuildServers()
        for w in windows { w.closeGuide() }
        return true
    }

    /// Checks a scanned address before it is saved. First a plain request that only that address
    /// can answer (`ServerProbe`), then one short control connection that reads who the computer is
    /// (`ServerPreview`). That connection attaches to nothing and carries no device id in its label,
    /// so the server drops it on close and the helper doesn't take it for this iPhone being open.
    func check(_ url: URL) async -> PairingCheck {
        #if DEBUG
        if let kind = Self.simulatedProblem { return .problem(.simulated(kind)) }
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
    /// are in. One landing at a time; a new one replaces it. `window`: where it was added, which
    /// may not be the one in use by then.
    func land(on config: ServerConfig, in window: WindowModel? = nil) {
        launchLeads(to: config.id)
        landing?.cancel()
        landing = Task { [weak self, window = window ?? front] in await self?.openWhenReady(config, in: window) }
    }

    /// Waits for `config`'s server to be online with a tab to show, then shows it. Ends without
    /// showing anything after `timeout`, when its task is cancelled, or as soon as the person has
    /// opened something themselves; the launch landing on the last tab by itself is no such move
    /// (`autoSelected`), or closed the window. True when it showed the tab.
    @discardableResult
    func openWhenReady(_ config: ServerConfig, in window: WindowModel? = nil, timeout: Double = 15, poll: Double = 0.2) async -> Bool {
        let window = window ?? front, before = window.selection
        let landings = window.autoSelects
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !Task.isCancelled, !window.closed,
              window.selection == before || window.autoSelects > landings && window.selection == window.autoSelected {
            if let s = server(config.id), s.phase == .online, show(config, in: window) { return true }
            try? await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000))
        }
        return false
    }

    /// Shows a server's active tab: a saved server that was scanned again, or one just added. A
    /// server that is down is tried now instead. True when a tab was shown.
    @discardableResult
    func show(_ config: ServerConfig, in window: WindowModel? = nil) -> Bool {
        guard let s = server(config.id) else { return false }
        guard s.phase == .online else { s.reconnect(); return false }
        for e in s.sessions {
            if let w = s.views[e.id]?.activeWindow {
                (window ?? front).openRequest = OpenRequest(selection: Selection(serverID: s.id, sessionID: e.id, windowID: w.id))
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

    // MARK: Undo Close

    /// Undo Close (`session.undo_close` on the Mac, `client.undo_close` on the server): reopens
    /// this phone's newest undoable close on that computer and shows it. The reopened panes have
    /// their old IDs and streams the close ended, so the panes kept for them are let go first. A
    /// session that comes back is attached as a new one: the tab waits for it, 5 s at most.
    func undoClose() async {
        guard let s = front.undoCloseServer else { return }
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
        let window = front
        guard let place = await s.undoClose() else { return }
        pool.dropClosedPanes(server: s.id)
        let end = Date().addingTimeInterval(5)
        while !window.openPane(s, session: place.session, window: place.window, block: place.block), Date() < end {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// A server's views changed: a new task's tab, and what the window shows.
    private func viewsChanged(on server: ServerConnection, old: [String: SessionView]) {
        if tasks.count > 0 { tasks.viewsChanged(on: server, old: old) }
        // One after the other: a tab that closed in both moves each to a tab of its own.
        for w in windows { w.viewsChanged(on: server, old: old) }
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
        let moving = Selection(serverID: server.id, sessionID: sid, windowID: wid)
        let focus = windows.contains { $0.selection == moving }
        Task { await server.transferTab(sid, wid, to: dest, before: before, focus: focus) }
    }

    /// A tab changed sessions on a computer (this iPhone's move or another client's), in the turn
    /// its views show it: its panes keep their terminals under the new session and open their
    /// streams through it, the tab on screen stays on screen, and the places that name it (recent
    /// tabs, Navigate Back) name the new session.
    private func tabMoved(on server: ServerConnection, _ m: TabMoves.Move) {
        pool.moved(server: server.id, blocks: m.blocks, from: m.from, to: m.to)
        let old = Selection(serverID: server.id, sessionID: m.from, windowID: m.window)
        let new = Selection(serverID: server.id, sessionID: m.to, windowID: m.window)
        for w in windows { w.placesMoved(m, on: server) }
        if recentTabs.contains(old) {
            recentTabs = TabHistory.moved(old, to: new, in: recentTabs)
            if !Self.isTestLaunch { saveRecentTabs() }
        }
        for w in windows where w.selection == old { w.selection = new }
        if !Self.isTestLaunch {
            if prefs.lastSelection == old { prefs.lastSelection = new }
            for (id, sel) in prefs.windowTabs where sel == old { prefs.windowTabs[id] = new }
        }
    }

    private func tabMoving(on server: ServerConnection, _ moving: TabMoves.Moving) {
        switch moving {
        case .began(let blocks): pool.moving(server: server.id, blocks: blocks)
        case .failed(let blocks): pool.moveFailed(server: server.id, blocks: blocks)
        }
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
        questions.becameActive()
        // The selected server is first in every order the governor keeps.
        reconnect.select(front.selection.flatMap { sel in servers.first { $0.id == sel.serverID && !$0.isSample } }?.control)
        // Back from the background: whoever still waited a turn starts now. At a launch they
        // keep their turns: `resume` would start them all at once.
        if fromBackground { startAllWaiting() }
        for s in servers where !waitingToStart.contains(s.id) { s.resume(fromBackground: fromBackground, suspended: suspended) }
        forward.becameActive()
        push.becameActive()
        glance.becameActive()
        tidy.becameActive()
        lastTab.load(for: front, servers)
        // A saved text on screen may have become too old meanwhile.
        if fromBackground { for w in windows { w.savedTabs.look() } }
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
                guard let stream = self?.server(pane.server)?.control.stream(block: pane.block), stream.isCurrent else { return nil }
                return stream.fenceCount
            },
            holds: { [weak self] look in
                guard let self, let server = self.server(look.pane.server),
                      // As last heard: the row may not show it yet.
                      server.currentMeta(look.pane.block)?.result == look.result else { return false }
                return self.awake.inViewNow.contains(look.pane)
                    && self.results.due(in: ResultLooker.panes(self), on: [server]).contains(look)
                    && VisiblePanes.onScreen(in: self).contains(look.pane.block)
            })
    }

    /// What the tidier reads of the servers: where each is, and which of its agents wait, once
    /// every agent's state has been read on a live connection.
    private func connectTidy() {
        tidy.servers = { [weak self] in
            (self?.servers ?? []).map { s in
                let known = s.agentsCurrent && s.control.state == .connected
                return NotificationTidy.Server(id: s.id.uuidString, url: s.config.url, hostName: s.hostName,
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
        actions.channel = { [weak self] in self?.actionChannel(to: $0, fromNotification: $1) }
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
        let block = key.blockID, serial = server.connectionSerial, locks = lock.locks
        let channel = LiveActionChannel(server) { [weak self, unowned server] in
            // A lock ends what hasn't left, as it does an answer (`ChoiceAnswers.locks`).
            guard self?.lock.locks == locks else { return .unsent }
            return AgentRowGuard.refusal(report, block: block, on: server, serial: serial, only: LaunchTab.autoOpen,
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
        if pool.isShown(server: server.id, block: block) { return true }
        return windows.contains { w in
            guard w.onScreen, let c = w.current, c.server === server else { return false }
            return ActivePane.of(c.window, phone: focusedPane[c.window.id]) == block
        }
    }

    /// The way to the pane an action from the watch names. Nil: the server is not one of the
    /// app's. It starts nothing: with the app in front and the server's connection up, that
    /// connection; otherwise (the system woke the app for this) one short connection, labelled
    /// without the device id, as the one that reads who a computer is. `fromNotification`: a button on a
    /// notification was tapped.
    func actionChannel(to target: WatchAction.Target, fromNotification: Bool = false) -> ActionChannel? {
        guard let server = servers.first(where: { $0.id.uuidString == target.server }) else { return nil }
        // An action for a computer that waits its turn at a launch: it waits no longer. Not in
        // the background, where nothing starts: the short connection below serves there. Nor for a
        // notification, whose tap makes one connection and no second beside it.
        if !inBackground, !fromNotification { startNow(server.id) }
        if mayConnect, !inBackground, server.control.state == .connected { return LiveActionChannel(server) }
        // The sample computer: a short connection of its own, inside the app.
        if server.isSample {
            guard let rex = sampleRex else { return nil }
            return OneShotActionChannel(control: RexControl(sample: rex, client: previewClient))
        }
        // A computer that has stopped answering, or a tunnel that looks down: no socket is
        // opened for the action, and it is answered as one that couldn't reach the computer.
        // The breaker is about the tailnet alone. A notification came from that computer since, so its
        // tap gets the one attempt (`shortHelper`); what the watch shows may be as old as what the app knows.
        if !fromNotification, server.control.dormant || reconnect.breakerOpen && server.control.sharesTailnet { return UnreachableActionChannel() }
        return OneShotActionChannel(control: makeControl(server.config, client: previewClient)) { [weak self, weak server] in
            // A server that was replaced meanwhile counts anew.
            guard let server, self?.server(server.id) === server else { return nil }
            return server.control.inputActivity
        }
    }

    /// A short connection's client: labelled without the device id.
    var previewClient: ClientInfo {
        ClientInfo(
            name: Brand.appName,
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            label: PushIdentity.previewLabel(deviceName: UIDevice.current.name))
    }

    /// Set from the background until the app is active again, so a return from Control Center or
    /// the app switcher's peek isn't taken for a wake.
    @ObservationIgnored private(set) var inBackground = false
    /// How long iOS stops the app while it is in the background (`ReturnRead`).
    @ObservationIgnored private let suspension = SuspensionWatch()

    /// The app is no longer in front, and may be closed in the app switcher without another word: the
    /// tab on screen is saved now, and again in the background with what came until then.
    func leftFront() {
        lastTab.save(front, servers)
    }

    /// The app went to the background: a connection that drops from now on is waking up when the
    /// app returns, not a problem (`ForegroundWake`).
    func enteredBackground() {
        // First: its background task must begin before anything else is queued.
        forward.enteredBackground()
        questions.enteredBackground()
        inBackground = true
        suspension.began()
        // Before the connections hear of it too: a pane's screen is live until then.
        lastTab.save(front, servers)
        // Before the connections hear of it: from then on nothing is known of their agents.
        let targets = BackgroundTask(name: "share_targets") {}, written = share.write()
        Task {
            await written.value
            targets.end()
        }
        links.clear()
        for w in windows { w.leftAction() }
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
    /// this waits up to `timeout` for the session to load. False if it never did. `scene`: the one
    /// the system brought to the front for the tap (`AppWindows.window(for:asked:)`).
    @discardableResult
    func open(_ route: PushRoute, scene: String? = nil, timeout: Double = 30) async -> Bool {
        leavesLaunchTab()
        let end = Date().addingTimeInterval(timeout)
        launchFollows(route)
        while true {
            if let s = source(of: route) {
                let w = window(holding: route.blockID, tab: route.windowID, on: s, asked: windowList.window(scene: scene))
                if w.openPane(s, session: route.sessionID, window: route.windowID, block: route.blockID, compose: route.compose) {
                    if let ask = route.ask, let block = route.blockID, let tab = w.openRequest {
                        lock.whenOpen(.request) { [weak w] in w?.choices.open(s, ask: ask, session: tab.selection.sessionID, block: block, over: tab) }
                    }
                    return true
                }
            }
            guard Date() < end else { return false }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// Something else than the tab a launch opens is asked for, and may take a while to come: the splash doesn't
    /// hurry for that tab.
    func leavesLaunchTab() { for w in windows { w.launchLive.end() } }

    /// The computer a push came from. A Beacon from before 0.13.0 calls a server without Tailscale by the
    /// path of its socket, which names no computer: then it is the one computer added with SSH that has the
    /// push's session loaded, if there is just one. Only for a tap, which types nothing.
    func source(of route: PushRoute) -> ServerConnection? {
        if let s = servers.first(where: { route.matches(id: $0.id.uuidString, serverURL: $0.config.url, hostName: $0.hostName) }) { return s }
        guard !PushRoute.isName(route.server), PushRoute.host(route.server) == nil else { return nil }
        let holding = servers.filter { $0.config.ssh != nil && $0.views[route.sessionID] != nil }
        return holding.count == 1 ? holding[0] : nil
    }

    // MARK: Links (controls)

    /// A `rexduo:` link from a control or a widget: `DeepLink` lists them, `PaneLink` is the one
    /// that names a pane, and `ActionLink` the one that asks about an action. Links only
    /// navigate, and a URL of another scheme does nothing. A link that arrives before the app's
    /// first screen is up waits for `releaseLinks()`, as a tapped push waits in `AppDelegate`.
    /// `place`: the window the system gave it to.
    func openLink(_ url: URL, in place: WindowModel? = nil) {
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
        if link != .plain(.open) { leavesLaunchTab() }
        // What the link asks for does not wait a turn at a launch: its computer starts now, or
        // every one for a link to whoever waits.
        switch link {
        case .pane(let pane): if let id = UUID(uuidString: pane.server) { startNow(id) }
        case .action(let action): if let id = UUID(uuidString: action.server) { startNow(id) }
        case .plain(.waiting): readEverythingNow()
        case .plain(.sample): startNow(SampleComputer.id)
        case .plain: break
        }
        launchFollows(link)
        guard linksReleased else {
            // `open` asks for nothing, so it never replaces a link that is waiting.
            if link != .plain(.open) { pendingLink = link }
            return
        }
        run(link, in: place)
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

    private func run(_ link: Link, in place: WindowModel? = nil) {
        let front = windowList.window(for: nil, asked: place)
        // Adding a computer asks something of the person, who is not known yet under the lock.
        if lock.hides, link == .plain(.pair) || link == .plain(.sample) {
            return lock.whenOpen(.link) { [weak self, weak place] in self?.run(link, in: place) }
        }
        switch link {
        case .plain(.open):
            // The app is in front, which is all it asks. The tab, a sheet and the agent board stay.
            break
        case .plain(.pair):
            // Only onto the bare app: a sheet or a cover that is up stays, and the link is dropped.
            guard !front.sheetUp, helperSetup.active == nil else { return }
            front.pairingStart = nil
            front.showPairing = true
            // Straight to pairing: the guide steps aside for this run (a cancel lands on the
            // empty state), and adding the computer ends the first run (`Prefs.servers`).
            front.guide = nil
        case .plain(.sample):
            // Already in the app: its tab. A sheet that is up is put away with the tab's request.
            if hasSample { return exploreSample() }
            // The card a scan of the code in the app gives, so adding it stays the person's tap,
            // with the same rule for what is up as `pair`.
            guard !front.sheetUp, helperSetup.active == nil else { return }
            front.prepareSamplePairing()
            front.showPairing = true
            front.guide = nil
        case .action(let action):
            // The card names a computer and an action, and has a button that runs it.
            lock.whenOpen(.link) { [weak front] in front?.openAction(action) }
        case .pane(let pane):
            // One link at a time; a new one replaces it.
            jump?.cancel()
            jump = Task { [weak self] in
                guard let self else { return }
                let step = await self.openPane(link: pane, in: front)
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
                let step = await self.openWaiting(in: front)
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
    /// When the phone first saw each waiting agent, by block. Tests pass their own.
    @ObservationIgnored var firstSeenWaiting: @MainActor () -> [String: Date] = { PhoneState.shared.waitingSince }

    /// Opens the agent that has waited longest, on any server, as a tapped push for it would: its
    /// pane is focused on the server and its tab is requested, which puts sheets and the agent
    /// board away. After a cold launch the servers are still syncing, so this waits for them;
    /// `OpenWaiting` holds the rules. With nobody waiting, no servers, or the wait run out, it
    /// does nothing at all: no notice and no haptic, unlike the pill and the shortcut.
    /// Returns the step that ended the wait.
    @discardableResult
    func openWaiting(in place: WindowModel? = nil, clock: OpenWaiting.Clock = .system, poll: TimeInterval = 0.1) async -> OpenWaiting.Step {
        readEverythingNow()
        let window = place ?? front
        var wait = OpenWaiting(began: clock.now(), arrived: Date(), before: window.selection)
        let landings = window.autoSelects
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
            let step = wait.step(servers: states, now: clock.now(), selection: window.selection,
                                 autoSelected: window.autoSelects > landings ? window.autoSelected : nil)
            switch step {
            case .wait:
                await clock.sleep(poll)
                if Task.isCancelled { return .nothing(.replaced) }
            case .open(let target):
                // No suspension since the lists were read, so the target is still in them.
                guard let key = waiting[target.server].first(where: { $0.blockID == target.block }) else {
                    return .nothing(.noneWaiting)
                }
                let server = servers[target.server]
                windowList.window(for: TabKey(server: server.id, window: key.windowID), asked: window)
                    .openRequest = OpenRequest(selection: Waiting.prepare(self, Waiting.Item(server: server, key: key)))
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
    func openPane(link: PaneLink, in place: WindowModel? = nil, clock: OpenWaiting.Clock = .system,
                  poll: TimeInterval = 0.1) async -> OpenPaneLink.Step {
        if let id = UUID(uuidString: link.server) { startNow(id) }
        let window = place ?? front
        let wait = OpenPaneLink(began: clock.now(), before: window.selection)
        let landings = window.autoSelects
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
                                 now: clock.now(), selection: window.selection,
                                 autoSelected: window.autoSelects > landings ? window.autoSelected : nil)
            switch step {
            case .wait:
                await clock.sleep(poll)
                if Task.isCancelled { return .nothing(.replaced) }
            case .open:
                // The tab that holds the pane now, whatever tab the link named.
                guard let server, self.window(holding: link.block, tab: nil, on: server, asked: window)
                    .openPane(server, session: session, window: nil, block: link.block) else {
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

    /// What `autoSelect()` decides from: the tab viewed last and what each server has synced, without
    /// the tabs other windows show.
    func launchTab(for window: WindowModel) -> LaunchTab {
        let shown = windowList.elsewhere(from: window)
        return LaunchTab(last: window.ownTab ?? (window.later ? nil : prefs.lastSelection), machines: servers.map { s in
            LaunchTab.Machine(id: s.id, state: s.synced ? .synced : s.showsOffline ? .down : .waiting,
                              sessions: CloseNext.Session.without(shown, s.sessions.compactMap { e in
                                  s.views[e.id].map { CloseNext.Session(id: e.id, windows: $0.windows.map(\.id), active: $0.activeWindowID) }
                              }, on: s.id))
        })
    }

    /// Whether a launch has a tab to show: the `-autoOpen` session's with a server, else the tab
    /// viewed last, on a computer still added. With nothing (no computers, the first run), no.
    static func launchHasTab(last: Selection?, servers: [UUID], autoOpen: Bool) -> Bool {
        if autoOpen { return !servers.isEmpty }
        // The sample's tabs are never remembered, but alone it always has one to show.
        if servers == [SampleComputer.id] { return true }
        guard let last else { return false }
        return servers.contains(last.serverID)
    }

    /// The computer a launch counts on opening a tab of: the one of the tab viewed last, until something leads it
    /// elsewhere (`launchLeads`). A test launch opens none of a real tab, and only knows which computer has its
    /// session when there is one.
    static func launchComputer(last: Selection?, servers: [UUID], autoOpen: Bool) -> UUID? {
        if autoOpen { return servers.count == 1 ? servers[0] : nil }
        return last.flatMap { servers.contains($0.serverID) ? $0.serverID : nil }
    }
}
