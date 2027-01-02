import Foundation

/// The starts of a host's panes off screen: none before the panes on screen are current, and on a slow link one after
/// another. What such a start brings, a whole history or what was missed, would share the link with the pane the person
/// waits for, and after a lost connection every live pane wants one in the same turn. Fresh starts and RESUMEs take a
/// turn, in the order asked. Only the fresh start of a pane nobody has seen doesn't: who loads it counts those.
///
/// **The hold.** No start goes while a pane on screen isn't current (`shownAreCurrent`), for `longestHold` seconds at
/// most, once for each connection: a pane that can't come back must not keep the others away.
///
/// A pane on screen never takes a turn and never waits: it starts at once, whoever holds the
/// turn, and a pane that comes on screen while it waits starts then.
///
/// A turn is always given back: by the stream when its snapshot ends or fails, when its RESUME is answered, when it
/// stops, parks or restarts, when its socket drops, when the host dies and when the app goes to the
/// background; and whatever a stream does, a turn ends by itself after `limit` seconds. That last one is no deadline on
/// the snapshot: the stream goes on, and the next one starts beside it.
@MainActor
final class SnapshotTurns {
    /// A stream's place: waiting, or holding the turn.
    final class Turn {}

    /// The longest the panes on screen are waited for, in seconds.
    static let longestHold = 10.0

    /// Whether every pane on screen shows what its program shows.
    var shownAreCurrent: @MainActor () -> Bool = { true }
    /// Whether the link is slow. On any other the starts go together, and nobody holds a turn.
    var oneByOne: @MainActor () -> Bool = { true }
    /// The longest a turn is held, in seconds.
    var limit: @MainActor () -> Double = { ReconnectPolicy.standard.connectDeadlineExpensive }
    /// The wait of a turn's limit; a test ends it by hand.
    var sleep: @MainActor (Double) async -> Void = { try? await Task.sleep(for: .milliseconds(Int(($0 * 1000).rounded()))) }
    /// The wait for the end of the hold; a test ends it by hand.
    var holdSleep: @MainActor (Double) async -> Void = { try? await Task.sleep(for: .milliseconds(Int(($0 * 1000).rounded()))) }

    private var held: Turn?
    private var deadline: Task<Void, Never>?
    private var hold: Task<Void, Never>?
    /// The panes on screen had their `longestHold` on this connection and are still not current.
    private var gaveUp = false
    private var waiting: [(turn: Turn, go: CheckedContinuation<Void, Never>)] = []

    var isHeld: Bool { held != nil }
    var waitingCount: Int { waiting.count }
    func holds(_ turn: Turn?) -> Bool { turn != nil && held === turn }
    /// Whether who asks now has to wait.
    var mustWait: Bool { held != nil && oneByOne() || !(gaveUp || shownAreCurrent()) }

    /// Returns when `turn` may start: at once with the panes on screen current and, on a slow link, nobody holding,
    /// otherwise after them and those ahead of it. It also returns when the turn is given back while it waits (`give`: the stream
    /// stopped, or its pane came on screen): the caller looks at its own state then, as after
    /// any wait.
    func take(_ turn: Turn) async {
        await withCheckedContinuation {
            waiting.append((turn, $0))
            next()
        }
    }

    /// The control connection has a welcome, and the streams have heard of it.
    func connected() {
        hold?.cancel()
        hold = nil
        gaveUp = false
        next()
    }

    /// The link is not slow any more: whoever waited only for a turn starts.
    func openUp() {
        held = nil
        deadline?.cancel()
        deadline = nil
        next()
    }

    /// A pane on screen became current or fell behind, or is none any more.
    func shownChanged() {
        if shownAreCurrent() { gaveUp = false }
        next()
    }

    /// Gives a turn back: the holder's, so the next one starts, or a waiter's, which stops
    /// waiting. Nothing for a turn that is neither (given back already, or timed out).
    func give(_ turn: Turn?) {
        guard let turn else { return }
        if held === turn {
            held = nil
            deadline?.cancel()
            deadline = nil
            next()
        } else if let i = waiting.firstIndex(where: { $0.turn === turn }) {
            waiting.remove(at: i).go.resume()
            next()
        }
    }

    private func next() {
        guard waiting.isEmpty || gaveUp || shownAreCurrent() else { return holdBack() }
        hold?.cancel()
        hold = nil
        guard !waiting.isEmpty else { return }
        if !oneByOne() {
            let all = waiting
            waiting = []
            for w in all { w.go.resume() }
            return
        }
        guard held == nil else { return }
        let w = waiting.removeFirst()
        grant(w.turn)
        w.go.resume()
    }

    /// One wait, which ends with its reason: the panes on screen are current, nobody waits, or the time is over.
    private func holdBack() {
        guard hold == nil else { return }
        let sleep = holdSleep
        hold = Task { @MainActor [weak self] in
            await sleep(Self.longestHold)
            guard !Task.isCancelled, let self else { return }
            self.hold = nil
            self.gaveUp = true
            self.next()
        }
    }

    private func grant(_ turn: Turn) {
        held = turn
        deadline?.cancel()
        let sleep = self.sleep, seconds = limit()
        deadline = Task { @MainActor [weak self] in
            await sleep(seconds)
            guard !Task.isCancelled, let self, self.held === turn else { return }
            self.held = nil
            self.deadline = nil
            self.next()
        }
    }
}
