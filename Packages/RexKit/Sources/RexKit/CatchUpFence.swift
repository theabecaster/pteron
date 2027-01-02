import Foundation

/// Says when a pane's screen may be behind its program, and when it has caught up.
///
/// A pane's screen is the user's picture of the program. Whenever that picture may be behind
/// (a pane that just opened, a stream that resumes after a drop or a wake, a pane that comes
/// back from the park, a fresh start), the fence is up. Input has no sequence number and is never
/// sent twice, so a key typed at a stale screen can't be taken back: `TerminalStream` keeps what is
/// typed in its queue until the fence is down, and then sends all of it or nothing.
///
/// **Up** (`raise`): the stream raises it. Raised again while it is up, it is the same fence, and an
/// arrival from before counts no more. After a control connection that was lost it goes up *quietly*:
/// input waits, and the sink hears of it only once something is typed (`show`), for the screen of that
/// moment is the one typed at. Nobody sees a fence that nobody needs.
///
/// **Down**, when all of these hold:
/// 1. the stream has arrived (`arrived`): the data socket's pong to a ping that left after the last
///    boundary (a WELCOME, the end of a snapshot or a screen read, a wake, a control connection that is
///    back). It comes behind what the server had written until then;
/// 2. no fit claim is on its way (`claimPending`);
/// 3. no byte and no message came for `quiet` (40 ms), or for `resizeQuiet` (60 ms) once our own
///    resize came back in the stream, while the program redraws for its new size. When that
///    resize changed the size (`resizeEchoed(changedSize:)`, `expectRedraw`) over a screen the
///    user saw, the quiet before the redraw's first byte is `redrawStart` (700 ms): an agent lays
///    out its whole transcript before it reprints it, and a key must not land in that reprint. Once the
///    stream has shown that no size changed (`expectsNoRedraw`), nothing is waited for;
/// 4. the sink has parsed everything it was given (`drained`), and nothing came meanwhile;
/// 5. at a pane's first showing (`showsFirst`), the sink has then put that screen on the display (`present`).
///
/// 3 is left out for a stream that never left its socket and brought nothing (`arrived(still:)`), and a
/// quiet fence needs 1 and 4 alone.
///
/// A program that never pauses would keep 3 from ever holding, and the pane could not be typed
/// into at all. So `cap` (300 ms) after 1 and 2 hold, the fence comes down once the sink has
/// parsed what it has: the screen then moves as the program writes, as it does on any busy
/// pane. While it waits for a redraw for our resize the cap is `redrawCap` (2.5 s), counted
/// from the resize.
///
/// **What it takes** (`takesInput`): nothing over a pane that shows nothing yet, nothing under a picture
/// (`screenCovered`), nothing at a pane's first showing, nothing once the sink shows another screen than the one it kept (`leftScreen`), and
/// nothing more once something typed behind it was lost (`refuse`): the rest of a line whose start was
/// dropped must not arrive alone.
///
/// Every wait goes through `sleep`, so tests skip them.
@MainActor
final class CatchUpFence {
    struct Timing: Sendable {
        var quiet: Duration = .milliseconds(40)
        var resizeQuiet: Duration = .milliseconds(60)
        var cap: Duration = .milliseconds(300)
        /// How long the sink keeps its screen still behind a fence. After that the user sees what came.
        var stillness: Duration = .seconds(1)
        /// Our own resize changed the pane's size: how long the program may take to begin its
        /// redraw. An agent lays out its whole transcript first (400 ms seen for a long one).
        var redrawStart: Duration = .milliseconds(700)
        /// The cap once our own resize changed the size, from the moment it came back: a long
        /// transcript reprinted over a slow link.
        var redrawCap: Duration = .milliseconds(2500)
    }

    var timing = Timing()
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// The fence shows: the sink keeps the screen of this moment.
    var onShow: (@MainActor () -> Void)?
    /// The sink's screen follows the stream again, and what came is parsed.
    var onMoved: (@MainActor () -> Void)?
    /// The stream has caught up: what waits is judged now, with the fence still up.
    var onLowering: (@MainActor () -> Void)?
    /// The fence is down. True when it had shown.
    var onDown: (@MainActor (Bool) -> Void)?
    /// Asks the sink to call back once it has parsed everything it was given so far.
    var drained: (@MainActor (@escaping @MainActor () -> Void) -> Void)?

    /// Asks the sink to put its screen on the display, and to call back once it is there.
    var present: ((@escaping @MainActor () -> Void) -> Void)?

    private(set) var isUp = false
    /// The sink was told, and keeps the screen that input is typed at.
    private(set) var isShown = false
    /// A fit claim is on its way: its resize will change the screen.
    private(set) var claimPending = false
    /// The stream is live again and has delivered what it had to (see "Down", 1).
    private(set) var hasArrived = false
    /// The fence stands over a screen the user saw.
    private var overScreen = false
    /// The pane is on screen for the first time, though its stream ran before that. Its screen is parsed, and nobody has
    /// seen it. Ends only as the fence comes down over a screen that was on the display: a pane that is left before
    /// that has its first showing still to come.
    private(set) var isFirstShowing = false
    /// Counts what makes an arrival or a claim's end too old to be the one that counts.
    private var boundaries = 0
    /// Something typed was lost behind this fence, and whoever lost it told the user.
    private(set) var hasRefused = false
    /// Another screen covers the one keys were typed at (`screenCovered`).
    private var covered = false
    /// What shows is no longer the screen the fence went up over (`leftScreen`).
    private(set) var hasLeftScreen = false
    /// Something came since the fence went up, or showed.
    private(set) var hasChanged = false
    /// The sink's screen follows the stream again: `Timing.stillness` is over, or the sink said so (`follows`).
    private var moves = false
    private var looking = false
    /// Our own resize came back in the stream since the fence went up.
    private var echoed = false
    /// That resize changed the pane's size: the program redraws for it.
    private var resized = false
    /// Output came since that resize: the redraw has begun.
    private var redrawing = false
    /// `Timing.redrawStart` is over, and it has not.
    private var redrawOverdue = false
    /// Counts those waits: only the newest ends one.
    private var redrawSerial = 0

    /// Counts fences: a wait begun under an older one does nothing.
    private(set) var epoch = 0
    /// Counts the fences that went up and the pictures laid over one, and not that they came down
    /// (`InputStamp`).
    private(set) var raises = 0
    /// Counts bytes, messages and changes of the conditions: a quiet wait that sees another
    /// value starts over.
    private var activity = 0
    /// The fence whose quiet wait is running. A wait left over from an older fence, still
    /// asleep, doesn't stand in for this one's.
    private var quietEpoch = -1
    /// Counts quiet waits: one that was started over gives way to the newer one.
    private var quietSerial = 0
    /// The `activity` after which it was quiet for the whole wait.
    private var quietSince = -1
    /// Counts the caps armed: only the newest lowers the fence (conditions 1 and 2 began to
    /// hold again, or our resize changed the size).
    private var capSerial = 0
    private var wasReady = false

    // MARK: The stream's side

    /// The screen may be behind from now on. `exact`: the user sees a screen, and it may still
    /// be the program's (false for a pane that shows nothing yet). `quietly`: nobody is told yet.
    func raise(exact: Bool, quietly: Bool = false) {
        hasArrived = false
        boundaries += 1
        if !isUp {
            epoch += 1
            raises += 1
            isUp = true
            overScreen = exact
            hasRefused = false
            covered = false
            hasChanged = false
        }
        if !quietly { show(exact: exact) }
        noteActivity()
    }

    /// The pane is on screen for the first time. The fence goes up for it in the same turn.
    func showsFirst() { isFirstShowing = true }

    /// Something is typed behind a quiet fence, or it is no longer to be quiet: from here on the screen
    /// keeps still.
    func show(exact: Bool) {
        guard isUp, !isShown else { return }
        isShown = true
        overScreen = exact
        hasChanged = false
        hasLeftScreen = false
        moves = false
        echoed = false
        // A redraw that was waited for as the pane parked, or since then, is due until the same moment.
        resized = exact && redrawMayBegin
        redrawing = false
        onShow?()
        noteActivity()
        let mine = epoch, sleep = self.sleep, stillness = timing.stillness
        Task { [weak self] in
            await sleep(stillness)
            guard let self, self.epoch == mine else { return }
            self.moves = true
            self.look()
        }
    }

    /// The stream has delivered what it owed, and the pong behind it: what comes now is what the
    /// program writes now. `still`: on the socket it had all along. If nothing came on it either, there is no
    /// replay and no redraw to wait for.
    func arrived(still: Bool = false) {
        guard isUp, !hasArrived else { return }
        hasArrived = true
        noteActivity()
        if !isShown {
            capSerial += 1
            lowerWhenDrained(epoch: epoch, cap: capSerial)
        } else if still, !hasChanged, ready, !awaitsRedraw {
            lowerWhenDrained(epoch: epoch, activity: activity)
        }
    }

    /// A message came, or something the stream can't say more of: the screen may no longer be
    /// the one the user saw.
    func changed() {
        guard isUp else { return }
        hasChanged = true
        noteActivity()
    }

    /// The program wrote. After our resize changed the size, its redraw has begun: the long
    /// wait for it to begin gives way to the redraw's quiet at once.
    func output() {
        guard isUp else { return }
        let began = resized && !redrawing
        if began { redrawing = true }
        changed()
        if began, ready { armQuiet(restart: true) }
    }

    /// Our own resize came back in the stream.
    ///
    /// `changedSize`: the pane had another size before it, so the program redraws (an agent
    /// reprints its whole transcript, often after a pause to lay it out). The fence waits for
    /// that redraw to begin and settle, up to `redrawCap`, so no key lands in the middle of it.
    func resizeEchoed(changedSize: Bool = false) {
        guard isUp else { return }
        echoed = true
        changed()
        if changedSize { awaitRedraw() }
    }

    /// Our resize was applied while the fence is up and may have changed the size, though the
    /// stream can't show it: a fresh stream's snapshot already has the new size, and the
    /// program's redraw comes after it. Waits for that redraw as for one the echo showed. Applied while the pane is
    /// parked, with no fence: the next one waits for what is left of the time (`show`), unless the redraw had begun
    /// before. `said`: the stream says that size, so what had begun is the redraw for it.
    func expectRedraw(said: Bool = false) {
        guard isUp else {
            if said, resized, redrawing { return }
            (resized, redrawing) = (true, false)
            return waitForRedraw()
        }
        guard !resized else {
            if !redrawing { waitForRedraw() }
            return
        }
        // Over nothing yet only the stream can say that a size changed.
        if overScreen { awaitRedraw() }
    }

    /// It did not change the size after all, so the program has nothing to redraw: what is left to wait for is
    /// what any return waits for. Told before the arrival.
    func expectsNoRedraw() { resized = false }

    /// Only over a screen the user saw, or is about to see for the first time: a pane that opens has nothing to keep still,
    /// and its keys are not held.
    private func awaitRedraw() {
        guard isShown, overScreen || isFirstShowing else { return }
        resized = true
        redrawing = false
        waitForRedraw()
        noteActivity()
        // The cap counts from here, at its own length: a pane that never goes quiet still
        // comes down.
        if ready { armCap() }
    }

    /// The redraw has `redrawStart` to begin, once, from the later of the resize's answer and its size in the stream.
    /// Neither the arrival, another message nor a park starts that over.
    private func waitForRedraw() {
        redrawOverdue = false
        redrawSerial += 1
        let serial = redrawSerial, sleep = self.sleep, start = timing.redrawStart
        Task { [weak self] in
            await sleep(start)
            guard let self, self.redrawSerial == serial, self.resized, !self.redrawing else { return }
            self.redrawOverdue = true
            // Else the quiet wait goes on, and ends with the fence.
            if self.ready, self.quietSince == self.activity { self.lowerWhenDrained(epoch: self.epoch, activity: self.activity) }
        }
    }

    /// The fence waits for the program's redraw for our resize (`expectRedraw`).
    var awaitsRedraw: Bool { isShown && resized }

    /// The host asked for a fit claim (true), or the claim ended: resized, given up or lost.
    func setClaimPending(_ pending: Bool) {
        guard pending != claimPending else { return }
        claimPending = pending
        boundaries += 1
        if isUp { noteActivity() }
    }

    /// The stream is over or parked: the fence is gone, and nothing is judged.
    func reset() {
        guard isUp else { return }
        down()
    }

    // MARK: Input

    /// Whether what is typed now may wait for the fence, or is lost.
    var takesInput: Bool { !isFirstShowing && overScreen && !covered && !hasLeftScreen && !hasRefused }

    /// Whether Ctrl-C may pass: not over no screen, or one that nobody has seen, nor under a picture.
    var letsInterrupt: Bool { !isFirstShowing && isShown && overScreen && !covered }

    /// Something typed is lost: nothing more is taken until the fence is down.
    func refuse() { hasRefused = isUp }

    /// The host laid a picture of a newer screen over the one keys were typed at, and a picture takes no
    /// input. Lasts until the fence comes down, also when the picture goes before that.
    func screenCovered() {
        guard isUp else { return }
        covered = true
        raises += 1
    }

    /// The sink no longer keeps its screen still, though the fence is up.
    func follows() { moves = isShown }

    /// The sink shows another screen than the one it kept. Lasts until the fence comes down: a key typed at
    /// that one would be compared with the first.
    func leftScreen() { hasLeftScreen = isShown }

    /// If the sink's screen follows the stream again, whoever compares it hears of it once all that came is
    /// parsed, also what came before the fence showed. One question at a time, until the screen is another.
    func look() {
        guard isShown, moves, !hasLeftScreen, !looking else { return }
        looking = true
        let mine = epoch, seen = activity
        ask { [weak self] in
            guard let self else { return }
            self.looking = false
            if self.epoch == mine { self.onMoved?() }
            if self.activity != seen { self.look() }
        }
    }

    // MARK: Coming down

    private var ready: Bool { hasArrived && !(isShown && claimPending) }

    private func noteActivity() {
        activity += 1
        let ready = isShown && ready
        if ready, !wasReady { armCap() }
        wasReady = ready
        if ready { armQuiet() }
    }

    /// One wait at a time: it starts over while bytes keep coming. `restart`: a new wait takes
    /// the place of the one asleep (the redraw began). A redraw that may still begin has a wait of its own
    /// beside this one (`waitForRedraw`), and the later of the two lowers the fence.
    private func armQuiet(restart: Bool = false) {
        guard restart || quietEpoch != epoch else { return }
        quietEpoch = epoch
        quietSerial += 1
        let mine = epoch, serial = quietSerial, sleep = self.sleep
        Task { [weak self] in
            while true {
                guard let self, self.epoch == mine, self.ready, self.quietSerial == serial else { break }
                let seen = self.activity
                await sleep(self.quietWait)
                guard self.epoch == mine, self.ready, self.quietSerial == serial else { break }
                guard self.activity == seen else { continue }
                self.quietEpoch = -1
                self.quietSince = seen
                if !self.redrawMayBegin { self.lowerWhenDrained(epoch: mine, activity: seen) }
                return
            }
            // Only this fence's own, newest wait gives the place back: a newer one has armed its own.
            if let self, self.quietEpoch == mine, self.quietSerial == serial { self.quietEpoch = -1 }
        }
    }

    /// The quiet that lowers the fence: longer once our resize came back, while the program redraws.
    private var quietWait: Duration { echoed ? timing.resizeQuiet : timing.quiet }

    /// No quiet lowers the fence until the redraw has begun, or is overdue.
    private var redrawMayBegin: Bool { resized && !redrawing && !redrawOverdue }

    private func armCap() {
        capSerial += 1
        let mine = epoch, serial = capSerial, sleep = self.sleep, cap = resized ? timing.redrawCap : timing.cap
        Task { [weak self] in
            await sleep(cap)
            guard let self, self.epoch == mine, self.ready, self.capSerial == serial else { return }
            self.lowerWhenDrained(epoch: mine, cap: serial)
        }
    }

    /// Comes down once the sink has parsed what it was given. With `activity`, only if nothing
    /// came meanwhile (then the quiet wait starts over). With `cap`, whatever came, unless a
    /// newer cap was armed: the stream started again and arrived anew, so what the sink has
    /// parsed is the stream before.
    private func lowerWhenDrained(epoch mine: Int, activity seen: Int? = nil, cap: Int? = nil) {
        ask { [weak self] in
            guard let self, self.epoch == mine, self.ready else { return }
            if let cap, self.capSerial != cap { return }
            if let seen, self.activity != seen {
                self.armQuiet()
                return
            }
            guard self.isFirstShowing, let present = self.present else { return self.lower() }
            let boundary = self.boundaries
            present { [weak self] in
                // What began meanwhile ends with a screen of its own.
                guard let self, self.epoch == mine, self.boundaries == boundary, self.ready else { return }
                self.isFirstShowing = false
                self.lower()
            }
        }
    }

    private func lower() {
        let mine = epoch
        onLowering?()
        guard epoch == mine else { return }
        resized = false
        down()
    }

    private func ask(_ done: @escaping @MainActor () -> Void) {
        if let drained { drained(done) } else { done() }
    }

    private func down() {
        let shown = isShown
        epoch += 1
        isUp = false
        isShown = false
        hasArrived = false
        onDown?(shown)
    }
}
