import Foundation

/// Keeps input away from a program state the user has not seen.
///
/// A pane's screen is the user's picture of the program. Whenever that picture may be behind
/// (a pane that just opened, a stream that resumes after a drop or a wake, a pane that comes
/// back from the park, a fresh start), the fence is up, and it comes down only when the stream
/// has caught up. Input has no sequence number and is never sent twice, so a key typed at a
/// stale screen can't be taken back: it is held, and sent only if the screen turned out to be
/// exact.
///
/// **Up** (`raise`): the stream raises it; raising it again while it is up changes nothing but
/// the wait for the stream. It also goes up as something is typed without a connection, or before
/// the data socket has answered for one that was lost (`lasting`).
///
/// **Down**, when all of these hold:
/// 1. the stream has arrived (`arrived`): the data socket's pong to a ping that left after the
///    WELCOME of a resume with no snapshot or screen read outstanding, after the end of a fresh
///    stream's snapshot, or at a wake. It comes behind what the server had written until then;
/// 2. no fit claim is on its way (`claimPending`);
/// 3. no byte and no message came for `quiet` (40 ms), or for `resizeQuiet` (60 ms) once our own
///    resize came back in the stream, while the program redraws for its new size. When that
///    resize changed the size (`resizeEchoed(changedSize:)`, `expectRedraw`) over a screen the
///    user saw, the quiet before the redraw's first byte is `redrawStart` (700 ms): an agent lays
///    out its whole transcript before it reprints it, and a key must not land in that reprint;
/// 4. the sink has parsed everything it was given (`drained`), and nothing came meanwhile.
///
/// 3 is left out for a stream that never left its socket and brought nothing (`arrived(still:)`).
///
/// A program that never pauses would keep 3 from ever holding, and the pane could not be typed
/// into at all. So `cap` (300 ms) after 1 and 2 hold, the fence comes down once the sink has
/// parsed what it has: the screen then moves as the program writes, as it does on any busy
/// pane. While it waits for a redraw for our resize the cap is `redrawCap` (2.5 s), counted
/// from the resize.
///
/// **Keys and pastes while it is up** (`hold`) are kept, already encoded, in order.
/// - Down with nothing received since it went up, over a screen the user saw (`exact`): they
///   go out, in order, through the stream's one queue.
/// - Down after something came, over a screen the user saw: they go the same way only if the
///   screen as parsed is the one on show when the fence went up, with the same cursor and the
///   same modes (`sameScreen`): a program that only redrew, for our resize or for nothing,
///   shows what the user typed at. Otherwise they are dropped and the user is told once
///   (`onDropped`, with why: the screen changed, or the stream was not back in time). Bytes
///   encoded under the old screen's modes are never sent to a new one.
///   A pane that shows nothing yet never sends held keys.
/// - Behind a `lasting` fence they wait as long as it takes. Else they live `heldLife` (1 s) from the
///   first one, and as long again when only the arrival's pong is still out then (`answerDue`). Once the stream has arrived, the fence's own cap (or the
///   redraw's) bounds the wait: no key is dropped in the quiet behind a pong that came in time.
///   Else they are dropped the same way.
///   After a drop, every later key of the same fence is dropped too, silently: the rest of a
///   line whose start was dropped must not arrive alone.
///
/// **Under a picture** (`screenCovered`): the host may show a still image of the newer screen while
/// the history behind it arrives. Keys held so far are dropped, and nothing is held or sent until
/// the fence is down, whatever the screen comes back as.
///
/// **Input queued before the fence went up** and not yet sent (behind a request that is out, or never
/// taken by a connection that broke) waits for it too, in the stream's queue, and is judged with the
/// held keys as one: all of it goes, in the order it was typed, or all is dropped (`onStale`).
///
/// **After a kept frame** (`mustCompare`): the host kept a frame on show while the app was away and
/// the stream ran on, so an exact fence says nothing about it. Input then goes only if the screen
/// is still that frame.
///
/// **Ctrl-C** alone may pass it (`yieldToInterrupt`): the stream says when.
///
/// **Everything else** (mouse reports, key-bound server actions, forwarded keys, typed paths)
/// is the caller's to drop while `isUp`; `noteDropped()` tells the user, once per fence.
///
/// Every wait goes through `sleep`, so tests skip them.
@MainActor
final class CatchUpFence {
    struct Timing: Sendable {
        var quiet: Duration = .milliseconds(40)
        var resizeQuiet: Duration = .milliseconds(60)
        var cap: Duration = .milliseconds(300)
        var heldLife: Duration = .seconds(1)
        /// Our own resize changed the pane's size: how long the program may take to begin its
        /// redraw. An agent lays out its whole transcript first (400 ms seen for a long one).
        var redrawStart: Duration = .milliseconds(700)
        /// The cap once our own resize changed the size, from the moment it came back: a long
        /// transcript reprinted over a slow link.
        var redrawCap: Duration = .milliseconds(2500)
    }

    var timing = Timing()
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// The fence went up or came down.
    var onChange: (@MainActor (Bool) -> Void)?
    /// Held keys to send now, in order.
    var onFlush: (@MainActor ([UInt8]) -> Void)?
    /// Why input was dropped.
    enum Drop: Sendable, Equatable {
        /// Output, a resize or a snapshot came: the screen is another one.
        case changed
        /// Nothing came, but the stream was not back in time, or the pane had no screen yet.
        case waiting
    }

    /// Input was dropped: at most once per fence.
    var onDropped: (@MainActor (Drop) -> Void)?
    /// Typed bytes were thrown away: held ones, or ones that came after a drop. Every time, and
    /// also on `reset()`, where nobody is told.
    var onDiscarded: (@MainActor () -> Void)?
    /// The fence comes down and what was typed must not go: input queued before it went up is
    /// the stream's to drop. True when it dropped any.
    var onStale: (@MainActor () -> Bool)?
    /// Asks the sink to call back once it has parsed everything it was given so far.
    var drained: (@MainActor (@escaping @MainActor () -> Void) -> Void)?
    /// Whether the screen as parsed is the one on show when the fence went up, with the same
    /// modes: the sink kept that screen on show, so keys typed meanwhile were typed at it.
    var sameScreen: (@MainActor () -> Bool)?
    /// Input queued before the fence went up waits for it.
    var inputWaits: (@MainActor () -> Bool)?
    /// The stream is back, and only the answer that says so for certain is still on its way.
    var answerDue: (@MainActor () -> Bool)?
    /// The fence is down, and the stream's socket has yet to say that the screen is current.
    var unproven: (@MainActor () -> Bool)?

    private(set) var isUp = false
    /// A fit claim is on its way: its resize will change the screen.
    private(set) var claimPending = false
    /// The stream is live again and has delivered what it had to (see "Down", 1).
    private var hasArrived = false
    /// Nothing came since the fence went up, over a screen the user saw.
    private var exact = false
    /// The fence went up over a screen the user saw: keys are held even after output came, and
    /// go if the screen comes back the same (`sameScreen`).
    private var overScreen = false
    /// Nothing was lost but the control connection: held keys don't expire.
    private var lasting = false
    /// An exact screen is not enough: it has to be the frame that was kept on show (`mustCompare`).
    private var comparesFrame = false
    /// Our own resize came back in the stream since the fence went up.
    private var echoed = false
    /// That resize changed the pane's size: the program redraws for it.
    private var resized = false
    /// Output came since that resize: the redraw has begun.
    private var redrawing = false
    private(set) var held: [UInt8] = []
    /// Something was dropped during this fence: nothing more is held, and the user was told.
    private var dropped = false
    /// Another screen covers the one keys were typed at (`screenCovered`): nothing more is held or
    /// sent, whatever the screen comes back as.
    private var covered = false
    private var waiters: [@MainActor () -> Void] = []

    /// Counts fences: a wait begun under an older one does nothing.
    private(set) var epoch = 0
    /// Counts the fences that went up and the pictures laid over one, and not that they came down
    /// (`InputStamp`).
    private(set) var raises = 0
    /// How often the stream said that input was lost or arrived in part (`dropHeld`).
    private(set) var losses = 0
    /// Counts bytes, messages and changes of the conditions: a quiet wait that sees another
    /// value starts over.
    private var activity = 0
    /// The fence whose quiet wait is running. A wait left over from an older fence, still
    /// asleep, doesn't stand in for this one's.
    private var quietEpoch = -1
    /// Counts quiet waits: one that was started over gives way to the newer one.
    private var quietSerial = 0
    /// Something came since the fence went up.
    private var changedSince = false
    /// Counts the caps armed: only the newest lowers the fence (conditions 1 and 2 began to
    /// hold again, or our resize changed the size).
    private var capSerial = 0
    private var wasReady = false
    /// The fence whose held keys have their expiry running.
    private var expiryEpoch = -1

    var heldCount: Int { held.count }

    // MARK: The stream's side

    /// The screen may be behind from now on. `exact`: the user saw a screen, and it may still
    /// be the program's (false for a pane that shows nothing yet). `lasting`: what is typed waits for
    /// the control connection, however long that takes.
    func raise(exact: Bool, lasting: Bool = false) {
        if isUp {
            // Still the same fence: the stream is on its way again.
            hasArrived = false
            noteActivity()
            return
        }
        epoch += 1
        raises += 1
        isUp = true
        hasArrived = false
        self.exact = exact
        overScreen = exact
        self.lasting = lasting
        comparesFrame = false
        echoed = false
        resized = false
        redrawing = false
        dropped = false
        covered = false
        changedSince = false
        held.removeAll()
        wasReady = false
        activity += 1
        onChange?(true)
    }

    /// The stream has delivered what it owed, and the pong behind it: what comes now is what the
    /// program writes now. `still`: on the socket it had all along, and nothing came in front of that
    /// pong, so there is no replay to wait for.
    func arrived(still: Bool = false) {
        guard isUp, !hasArrived else { return }
        hasArrived = true
        noteActivity()
        if still, exact, ready { lowerWhenDrained(epoch: epoch, activity: activity) }
    }

    /// A message came, or something the stream can't say more of: the screen may no longer be
    /// the one the user saw.
    func changed() {
        guard isUp else { return }
        exact = false
        changedSince = true
        // Keys held for a screen that changed go only if it comes back the same (`sameScreen`).
        if !held.isEmpty, !overScreen { drop() }
        noteActivity()
    }

    /// The user is back at a frame that was kept on show while the stream ran on: input goes only
    /// if the screen is still that one. Lasts until the fence comes down, through any drop.
    func mustCompare() {
        guard isUp else { return }
        comparesFrame = true
    }

    /// The pane is gone: held keys can never be sent, and the user is told.
    func paneGone() {
        guard isUp else { return }
        exact = false
        changedSince = true
        if !held.isEmpty { drop() }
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
    /// program's redraw comes after it. Waits for that redraw as for one the echo showed. A
    /// resize to the size the pane had costs `redrawStart` once, with nothing lost.
    func expectRedraw() {
        guard isUp, !resized else { return }
        awaitRedraw()
    }

    /// Only over a screen the user saw: a pane that opens has nothing to keep still, and its
    /// keys are not held.
    private func awaitRedraw() {
        guard overScreen else { return }
        resized = true
        redrawing = false
        noteActivity()
        // The cap counts from here, at its own length: a pane that never goes quiet still
        // comes down.
        if ready { armCap() }
    }

    /// The fence waits for the program's redraw for our resize (`expectRedraw`).
    var awaitsRedraw: Bool { isUp && resized }

    /// The host asked for a fit claim (true), or the claim ended: resized, given up or lost.
    func setClaimPending(_ pending: Bool) {
        guard pending != claimPending else { return }
        claimPending = pending
        if isUp { noteActivity() }
    }

    /// The stream is over or parked: the fence is gone with everything it held, and nobody is
    /// told. Work that waited for it (`whenDown`) is dropped.
    func reset() {
        epoch += 1
        discardHeld()
        waiters.removeAll()
        dropped = false
        covered = false
        guard isUp else { return }
        isUp = false
        onChange?(false)
    }

    // MARK: Input

    /// Takes typed bytes while the fence is up. False when it is down: the caller sends them.
    func hold(_ bytes: [UInt8]) -> Bool {
        guard isUp else { return false }
        // A pane that shows nothing has no screen to type at; after a drop the rest goes too.
        guard exact || overScreen, !dropped, !covered else {
            onDiscarded?()
            drop()
            return true
        }
        held.append(contentsOf: bytes)
        if !lasting { armExpiry() }
        return true
    }

    /// The caller dropped input because the fence is up (an action bound to a key, say).
    func noteDropped() {
        guard isUp else { return }
        drop()
    }

    /// The host laid a picture of a newer screen over the one keys were typed at: what is held was
    /// not typed at it, and a picture takes no input. The user is told only if something is lost.
    /// Lasts until the fence comes down, also when the picture goes before that.
    func screenCovered() {
        guard isUp else { return }
        if !held.isEmpty { drop() }
        covered = true
        raises += 1
    }

    /// What was typed before these keys is lost, or arrived in part: they don't go without it, nor
    /// does what is typed behind this fence from here on. Whoever lost it tells the user.
    func dropHeld() {
        losses += 1
        // Down, it holds something only while it comes down (`lower`).
        guard isUp else { return discardHeld() }
        dropped = true
        discardHeld()
    }

    /// Input was lost, and what waits behind it is dropped already.
    func countLoss() { losses += 1 }

    /// Something waits for `proven` (`whenDown`).
    var isAwaited: Bool { !waiters.isEmpty }

    /// Runs `body` now if the screen is current, else when the fence comes down or the socket has
    /// answered with the fence still down (`proven`). Never if the stream is stopped or parked first.
    func whenDown(_ body: @escaping @MainActor () -> Void) {
        guard isUp || unproven?() == true else { return body() }
        waiters.append(body)
    }

    /// The socket answered, and the fence never had to go up.
    func proven() {
        guard !isUp else { return }
        let waiting = waiters
        waiters.removeAll()
        for body in waiting { body() }
    }

    /// Whether Ctrl-C may pass: not over no screen, nor under a picture.
    var letsInterrupt: Bool { isUp && overScreen && !covered }

    /// Ctrl-C passes. What was typed before it doesn't go, neither ahead of it nor after it, and the user
    /// is told. `queued`: some of that waits in the stream's queue. `interrupts`: what is held is Ctrl-C as
    /// well, and is given back to go with it.
    func yieldToInterrupt(queued: Bool, interrupts: Bool) -> [UInt8] {
        let first = interrupts ? held : []
        if interrupts { held.removeAll() }
        if queued || !held.isEmpty { drop() }
        return first
    }

    private func discardHeld() {
        guard !held.isEmpty else { return }
        held.removeAll()
        onDiscarded?()
    }

    private func drop() {
        discardHeld()
        guard !dropped else { return }
        dropped = true
        onDropped?(changedSince ? .changed : .waiting)
    }

    private func armExpiry() {
        guard expiryEpoch != epoch else { return }
        expiryEpoch = epoch
        let mine = epoch, sleep = self.sleep, life = timing.heldLife
        Task { [weak self] in
            await sleep(life)
            // One round trip decides about them now.
            if let self, self.epoch == mine, self.isUp, self.answerDue?() == true { await sleep(life) }
            // The stream has arrived: the cap bounds the wait, and the keys go when it is over, if the
            // screen is the same.
            while let self, self.epoch == mine, self.isUp, self.ready {
                await sleep(self.resized ? self.timing.redrawCap : self.timing.cap)
            }
            guard let self, self.epoch == mine, self.isUp, !self.held.isEmpty else { return }
            self.drop()
        }
    }

    // MARK: Coming down

    private var ready: Bool { hasArrived && !claimPending }

    private func noteActivity() {
        activity += 1
        let ready = ready
        if ready, !wasReady { armCap() }
        wasReady = ready
        if ready { armQuiet() }
    }

    /// One wait at a time: it starts over while bytes keep coming. `restart`: a new wait takes
    /// the place of the one asleep (the redraw began during the long wait for it).
    private func armQuiet(restart: Bool = false) {
        guard restart || quietEpoch != epoch else { return }
        quietEpoch = epoch
        quietSerial += 1
        let mine = epoch, serial = quietSerial, sleep = self.sleep
        Task { [weak self] in
            while true {
                guard let self, self.epoch == mine, self.isUp, self.ready, self.quietSerial == serial else { break }
                let seen = self.activity
                await sleep(self.quietWait)
                guard self.epoch == mine, self.isUp, self.ready, self.quietSerial == serial else { break }
                guard self.activity == seen else { continue }
                self.quietEpoch = -1
                self.lowerWhenDrained(epoch: mine, activity: seen)
                return
            }
            // Only this fence's own, newest wait gives the place back: a newer one has armed its own.
            if let self, self.quietEpoch == mine, self.quietSerial == serial { self.quietEpoch = -1 }
        }
    }

    /// The quiet that lowers the fence: longer once our resize came back, while the program
    /// redraws, and longest until that redraw has begun.
    private var quietWait: Duration {
        if resized, !redrawing { return timing.redrawStart }
        return echoed ? timing.resizeQuiet : timing.quiet
    }

    private func armCap() {
        capSerial += 1
        let mine = epoch, serial = capSerial, sleep = self.sleep, cap = resized ? timing.redrawCap : timing.cap
        Task { [weak self] in
            await sleep(cap)
            guard let self, self.epoch == mine, self.isUp, self.ready, self.capSerial == serial else { return }
            self.lowerWhenDrained(epoch: mine, cap: serial)
        }
    }

    /// Comes down once the sink has parsed what it was given. With `activity`, only if nothing
    /// came meanwhile (then the quiet wait starts over). With `cap`, whatever came, unless a
    /// newer cap was armed: the stream started again and arrived anew, so what the sink has
    /// parsed is the stream before.
    private func lowerWhenDrained(epoch mine: Int, activity seen: Int? = nil, cap: Int? = nil) {
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self, self.epoch == mine, self.isUp, self.ready else { return }
            if let cap, self.capSerial != cap { return }
            if let seen, self.activity != seen {
                self.armQuiet()
                return
            }
            self.lower()
        }
        if let drained { drained(finish) } else { finish() }
    }

    private func lower() {
        // What waits in the queue was typed before the held keys: both go, in that order, or neither,
        // so a later key never arrives without the ones before it. Over a screen that changed they go if
        // it came back the same: a program that redrew, for a new size or for the one it had, shows
        // what the user typed at.
        let keys = held
        if !keys.isEmpty || inputWaits?() == true,
           dropped || covered || !overScreen || (!exact || comparesFrame) && sameScreen?() != true {
            if comparesFrame { changedSince = true }
            if !keys.isEmpty { drop() }
            // The stream says there that input is lost (`dropHeld`), which is no notice yet.
            let told = dropped
            if onStale?() == true, !told {
                dropped = true
                onDropped?(changedSince ? .changed : .waiting)
            }
        }
        let send = !held.isEmpty
        epoch += 1
        isUp = false
        let lost = losses, mine = epoch
        onChange?(false)
        // What went first as the fence came down may have ended in part. These were typed behind it, and
        // are gone by now (`dropHeld`), unless another fence went up in between.
        if epoch == mine { held.removeAll() }
        if send { if losses == lost { onFlush?(keys) } else if epoch != mine { onDiscarded?() } }
        proven()
    }
}
