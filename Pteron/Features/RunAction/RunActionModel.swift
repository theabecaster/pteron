import Foundation
import GlanceModel
import Observation

/// The card a control, a widget or a shortcut opens for one of a computer's Rex actions: it asks,
/// runs the action once, and says what came of it (docs/glance.md, Run Rex Action).
///
/// Rex doesn't say which actions do harm, so nothing runs without the card's own Run. That
/// button works only for the action as the computer has it at that moment, over a live connection,
/// and not for the first moments the card or the action shows, when a tap was meant for something else.
@MainActor
@Observable
final class RunActionModel: Identifiable {
    enum Step: Equatable {
        /// Waiting for the computer and its list of actions.
        case connecting
        case ready
        case running
        /// Nothing was sent, so it may be tried again.
        case unreachable
        case over(Outcome)
    }

    struct Outcome: Equatable {
        var text: String
        var detail: String?
        var ran = false
        /// All of it, for a notice and for VoiceOver.
        var words: String { [text, detail].compactMap { $0 }.joined(separator: " ") }
    }

    struct Computer: Equatable {
        var name: String
        var connected: Bool
    }

    /// The action as the computer has it now. `version`: its configuration file's, which changes
    /// also when only what the action does was changed (`KeymapStore.readAction`).
    struct Live: Equatable, Sendable {
        var action: LuaAction?
        var version: String
    }

    enum Look: Equatable, Sendable {
        case found(Live)
        case refused(String)
        /// No answer.
        case lost
    }

    /// The app, passed in so tests have their own.
    struct Parts {
        /// The link's computer. Nil when the app doesn't have it.
        var computer: @MainActor () -> Computer?
        /// Asks for one attempt to connect, now.
        var reach: @MainActor () -> Void
        var look: @MainActor () async -> Look
        /// Runs the action by its title, once.
        var run: @MainActor (String) async -> GoToCenter.RunEnd
        /// The card was closed before the run ended.
        var tell: @MainActor (Outcome) -> Void
        var closed: @MainActor () -> Void
        /// The app is in front, and the lock's cover isn't over it.
        var active: @MainActor () -> Bool
        var clock = OpenWaiting.Clock.system
    }

    /// How long Run is off after the card or its action came up.
    static let settles: TimeInterval = 0.6
    /// How long the card waits for the computer.
    static let wait: TimeInterval = 12
    static let poll: TimeInterval = 0.1
    /// How long "Deploy ran" stays.
    static let lingers: TimeInterval = 2

    let link: ActionLink
    private(set) var step = Step.connecting
    /// What is different from what the person tapped or read.
    private(set) var note: String?
    private(set) var live: Live?
    private(set) var computer: String?
    /// Out of the way of a question the action asks, which shows in the palette.
    var aside = false

    private var armed = false
    @ObservationIgnored private var onScreen = false
    /// The request left, or is leaving, and has no answer yet.
    @ObservationIgnored private(set) var sent = false
    @ObservationIgnored private(set) var isClosed = false
    /// The run ended while the app was not in front.
    @ObservationIgnored private var unseen = false
    /// The window's that shows the card (`reopened`).
    @ObservationIgnored private var parts: Parts
    @ObservationIgnored private var arming: Task<Void, Never>?
    @ObservationIgnored private(set) var work: Task<Void, Never>?
    @ObservationIgnored private let wait = DismissalWait()

    init(link: ActionLink, parts: Parts) {
        self.link = link
        self.parts = parts
        computer = parts.computer()?.name
        find()
    }

    /// The action's title, the computer's own once it is known.
    var title: String { live?.action?.title ?? link.title }
    var canRun: Bool { step == .ready && armed }
    /// Run was tapped, and there is no word yet of how it ended.
    var isRunning: Bool { step == .running }
    /// Nothing was sent, and it may still be.
    var asks: Bool {
        switch step {
        case .connecting, .ready, .unreachable: true
        case .running: !sent
        case .over: false
        }
    }

    // MARK: Finding it

    private func find() {
        step = .connecting
        work?.cancel()
        work = Task { [weak self] in
            await self?.connect()
        }
    }

    private func connect() async {
        parts.reach()
        let end = parts.clock.now() + Self.wait
        while true {
            guard let c = parts.computer() else { return over(Messages.actionComputerGone) }
            computer = c.name
            if c.connected {
                let look = await parts.look()
                if Task.isCancelled { return }
                switch look {
                case .found(let live): return show(live)
                case .refused(let why): return over(why)
                case .lost: break
                }
            }
            guard parts.clock.now() < end else {
                step = .unreachable
                return
            }
            await parts.clock.sleep(Self.poll)
            if Task.isCancelled { return }
        }
    }

    private func show(_ now: Live) {
        let name = computer ?? ""
        guard let action = now.action else { return over(Messages.actionGone(title, computer: name)) }
        guard !action.needsArguments else { return over(Messages.actionNeedsDetails(action.title)) }
        if let live, live != now {
            note = Messages.actionChanged(computer: name)
        } else if live == nil, let called = link.called, called != String(action.title.prefix(ActionList.titleLimit)) {
            note = Messages.actionRenamed(called, computer: name)
        }
        live = now
        step = .ready
        arm()
    }

    /// Run works again in a moment, once the card is on screen.
    private func arm() {
        armed = false
        arming?.cancel()
        guard onScreen else { return }
        arming = Task { [weak self, clock = parts.clock] in
            await clock.sleep(Self.settles)
            guard !Task.isCancelled else { return }
            self?.armed = true
        }
    }

    /// The card is on screen.
    func appeared() {
        onScreen = true
        arm()
    }

    /// The same link was opened again. False when this card has nothing more to ask.
    func again() -> Bool {
        switch step {
        case .connecting, .running: return true
        case .ready:
            arm()
            return true
        case .unreachable, .over: return false
        }
    }

    // MARK: Running it

    /// Run was tapped. The computer is asked once more: what was read on the card is what runs.
    /// Never while the app isn't in front or the lock's cover hides the card, whatever asks for it.
    func run() {
        guard canRun, !isClosed, parts.active(), let shown = live else { return }
        step = .running
        armed = false
        note = nil
        // Holds this card until the end, also once it is closed.
        work = Task { await self.perform(shown) }
    }

    private func perform(_ shown: Live) async {
        guard parts.computer()?.connected == true else { return finish(.notSent) }
        let look = await parts.look()
        // Closed, or the app was left, before anything was sent.
        guard !isClosed, !Task.isCancelled else { return }
        guard parts.active() else { return resigned() }
        switch look {
        case .found(let now) where now == shown: break
        case .found(let now): return show(now)
        case .refused(let why): return over(why)
        case .lost: return finish(.notSent)
        }
        sent = true
        let end = await parts.run(title)
        sent = false
        finish(end)
    }

    private func finish(_ end: GoToCenter.RunEnd) {
        let name = computer ?? ""
        unseen = !parts.active()
        switch end {
        case .ran(let queued):
            // Steps for the app would act on whatever tab happens to be on screen here.
            over(Messages.actionRan(title, computer: name), detail: queued.isEmpty ? nil : Messages.actionSkipped, ran: true)
        case .notSent:
            guard !isClosed else { return parts.tell(Outcome(text: Messages.actionUnreached(title, computer: name))) }
            step = .unreachable
        case .failed(let why):
            over(why, detail: Messages.actionPartly)
        case .unknown:
            over(Messages.actionUnknown(title))
        }
    }

    private func over(_ text: String, detail: String? = nil, ran: Bool = false) {
        let outcome = Outcome(text: text, detail: detail, ran: ran)
        note = nil
        step = .over(outcome)
        if isClosed { parts.tell(outcome) }
    }

    /// Try Again, where nothing was sent. It asks again too.
    func tryAgain() {
        guard step == .unreachable else { return }
        find()
    }

    // MARK: Going away

    /// Cancel, Close or a swipe down. A run that left goes on, and a notice says how it ended.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        arming?.cancel()
        if !isRunning { work?.cancel() }
        parts.closed()
    }

    /// Opened again while its run goes on, by the window whose `parts` these are: it closes there from
    /// now on, and Try Again runs from there.
    func reopened(_ parts: Parts) {
        self.parts = parts
        isClosed = false
        aside = false
    }

    /// The app stops being active: the phone is being locked, or Control Center opens. A Run that
    /// hasn't left yet counts no more, and the card asks again.
    func resigned() {
        guard isRunning, !sent, !isClosed else { return }
        note = Messages.actionLeft
        find()
    }

    /// The app is active again: how a run ended is on screen now.
    func returned() { unseen = false }

    /// The app left the front. A question nobody answered doesn't wait for the next time; what
    /// became of a run does.
    func left() {
        switch step {
        case .running where sent: break
        case .over(let outcome) where !outcome.ran || unseen: break
        case .unreachable where unseen: break
        default: close()
        }
    }

    /// "Deploy ran" goes by itself.
    func linger() async {
        guard case .over(let outcome) = step, outcome.ran else { return }
        await parts.clock.sleep(Self.lingers)
        if !Task.isCancelled { close() }
    }

    /// Takes the card off the screen, then runs `show`.
    func stepAside(_ show: @escaping @MainActor () -> Void) {
        wait.hold(show)
        aside = true
    }

    /// The sheet has gone from the screen.
    func dismissed() { wait.dismissed() }
}
