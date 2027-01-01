import Foundation

/// The starts of a host's panes off screen: none before the panes on screen are current, and one after another. What
/// such a start brings, a whole history or what was missed, would share the link with the pane the person waits
/// for, and after a lost connection every live pane wants one in the same turn. Fresh starts and RESUMEs take a
/// turn, in the order asked. Only the fresh start of a pane nobody has seen doesn't: who loads it counts those.
///
/// **The hold.** From each welcome of the control connection, and from a start that is asked for while nobody has a
/// turn, no turn begins until every pane on screen is current (`shownAreCurrent`), for `longestHold` seconds at
/// most: a pane that can't come back must not keep the others away.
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

    /// The longest the panes on screen are waited for, in seconds, and how often they are looked at.
    static let longestHold = 10.0, holdStep = 0.05
    private static let holdSteps = Int((longestHold / holdStep).rounded())

    /// Whether every pane on screen shows what its program shows.
    var shownAreCurrent: @MainActor () -> Bool = { true }
    /// The longest a turn is held, in seconds.
    var limit: @MainActor () -> Double = { ReconnectPolicy.standard.connectDeadlineExpensive }
    /// The wait of a turn's limit; a test ends it by hand.
    var sleep: @MainActor (Double) async -> Void = { try? await Task.sleep(for: .milliseconds(Int(($0 * 1000).rounded()))) }
    /// The steps of the hold; a test passes them by hand.
    var holdSleep: @MainActor (Double) async -> Void = { try? await Task.sleep(for: .milliseconds(Int(($0 * 1000).rounded()))) }

    private var held: Turn?
    private var deadline: Task<Void, Never>?
    private var hold: Task<Void, Never>?
    private var waiting: [(turn: Turn, go: CheckedContinuation<Void, Never>)] = []

    var isHeld: Bool { held != nil }
    var waitingCount: Int { waiting.count }
    func holds(_ turn: Turn?) -> Bool { turn != nil && held === turn }
    /// Whether who asks now has to wait.
    var mustWait: Bool { held != nil || hold != nil || !shownAreCurrent() }

    /// Returns when `turn` may start: at once with nobody holding and the panes on screen current, otherwise after
    /// them and those ahead of it. It also returns when the turn is given back while it waits (`give`: the stream
    /// stopped, or its pane came on screen): the caller looks at its own state then, as after
    /// any wait.
    func take(_ turn: Turn) async {
        if held == nil, hold == nil {
            if shownAreCurrent() { return grant(turn) }
            holdBack()
        }
        await withCheckedContinuation { waiting.append((turn, $0)) }
    }

    /// The control connection has a welcome, and the streams have heard of it.
    func connected() {
        hold?.cancel()
        hold = nil
        if shownAreCurrent() { next() } else { holdBack() }
    }

    private func holdBack() {
        let sleep = holdSleep
        hold = Task { @MainActor [weak self] in
            for _ in 0..<Self.holdSteps where self?.shownAreCurrent() == false {
                await sleep(Self.holdStep)
                guard !Task.isCancelled else { return }
            }
            guard let self else { return }
            self.hold = nil
            self.next()
        }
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
        }
    }

    private func next() {
        guard held == nil, hold == nil, !waiting.isEmpty else { return }
        let w = waiting.removeFirst()
        grant(w.turn)
        w.go.resume()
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
