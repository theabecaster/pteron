import Foundation

/// Which terminal streams on one control connection have typed input on its way: a write in
/// flight or queued (`TerminalStream.hasPendingInput`), and which panes a write that went past their stream (`writePast`). A long read on the same connection (a
/// share of a pane's whole output) waits here before each request, so a keystroke's reply never
/// queues behind more than one of the read's requests.
///
/// Observed, never polled: `idle()` returns when the last stream's input has gone out, or when
/// the connection drops, since input waits for the next connection and the read can't go on.
@MainActor
public final class InputActivity {
    private struct Weak {
        weak var stream: AnyObject?
    }
    /// Weak, as a second guard: a stream says when it stops and when it goes (`remove`), and one
    /// that went without either holds no reader back, as `busy` skips it.
    private var pending: [ObjectIdentifier: Weak] = [:]
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// The connection is up. `RexControl` says so on every change of its state.
    public private(set) var connected = true

    /// How often something was given to a stream of each pane to type or run, also what waits
    /// behind its fence. It outlives streams and connections. Two equal counts: nothing was typed
    /// in that pane on this phone between them. A focus report the terminal sends by itself is left out.
    private var typed: [String: Int] = [:]
    public func typed(in block: String) -> Int { typed[block] ?? 0 }
    /// The same in all panes together.
    public var typedCount: Int { typed.values.reduce(0, +) }
    func noteTyped(in block: String) {
        typed[block, default: 0] += 1
        onTyped?()
    }
    /// Something was given to a stream to type or run, in the turn in which it was.
    public var onTyped: (() -> Void)?
    /// Nothing is on its way any more.
    public var onIdle: (() -> Void)?

    public init() {}

    /// True while some pane has input on its way.
    public var busy: Bool { !past.isEmpty || pending.values.contains { $0.stream != nil } }

    /// The same for one pane.
    public func busy(in block: String) -> Bool {
        isWrittenPast(block) || pending.values.contains { (($0.stream as? TerminalStream)?.blockID ?? ($0.stream as? Expected)?.block) == block }
    }

    /// Input that a pane's stream is about to be given: a message that is being saved first.
    @MainActor
    public final class Expected {
        fileprivate let block: String
        private weak var activity: InputActivity?

        fileprivate init(_ block: String, _ activity: InputActivity) {
            self.block = block
            self.activity = activity
        }

        /// The stream has it, or it won't come.
        public func end() { activity?.remove(ObjectIdentifier(self)) }
    }

    /// Counts input for a pane as typed and as on its way before its stream has it, until `end()`.
    /// What would write there meanwhile waits for it or sees that something was typed.
    public func expect(in block: String) -> Expected {
        noteTyped(in: block)
        let input = Expected(block, self)
        pending[ObjectIdentifier(input)] = Weak(stream: input)
        return input
    }

    /// Such input for the pane is still to come. What would write there now would go before it.
    public func expects(in block: String) -> Bool { pending.values.contains { ($0.stream as? Expected)?.block == block } }

    /// The writes that are out past a pane's stream, by pane, and who goes on when a pane has none left.
    private var past: [String: Int] = [:]
    var pastEnded: ((String) -> Void)?
    func isWrittenPast(_ block: String) -> Bool { past[block] != nil }

    /// Makes a write to a pane that has no stream, or one nobody has looked at yet. That pane may come on screen before
    /// the answer is in: what is typed there then waits for it, as behind a write of its own.
    public func writePast<T>(_ block: String, _ write: () async -> T) async -> T {
        past[block, default: 0] += 1
        defer {
            past[block] = past[block].flatMap { $0 > 1 ? $0 - 1 : nil }
            if past[block] == nil { pastEnded?(block) }
            if !busy { wake() }
        }
        return await write()
    }

    /// Waits until what was typed in a pane has gone out, `limit` at most; `busy(in:)` tells whether it has.
    public func settle(_ block: String, within limit: Duration) async {
        guard busy(in: block) else { return }
        let gone = Task { await idle() }
        let late = Task {
            try? await Task.sleep(for: limit)
            gone.cancel()
        }
        await gone.value
        late.cancel()
    }

    /// A stream's input went out, or some came in.
    func set(_ stream: AnyObject, pending isPending: Bool) {
        if isPending {
            pending[ObjectIdentifier(stream)] = Weak(stream: stream)
        } else {
            remove(ObjectIdentifier(stream))
        }
    }

    /// A stream stopped or went away: its input no longer counts.
    func remove(_ stream: ObjectIdentifier) {
        guard pending.removeValue(forKey: stream) != nil else { return }
        if !busy {
            pending = [:]
            wake()
        }
    }

    /// The connection came up or went down. Down, every waiter returns.
    func connection(_ up: Bool) {
        guard up != connected else { return }
        connected = up
        if !up { wake() }
    }

    private func wake() {
        let w = waiters
        waiters = [:]
        for (_, c) in w { c.resume() }
        if !busy { onIdle?() }
    }

    /// Returns once no stream has input on its way, at once if none has. It also returns when
    /// the connection is down and when the task is cancelled: the caller checks both itself.
    public func idle() async {
        // A stream's input can look gone for a moment inside one turn (an item that is sent
        // again goes back in the queue), so a woken waiter looks again.
        while busy, connected, !Task.isCancelled { await wait() }
    }

    private func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                if !busy || !connected || Task.isCancelled { c.resume() } else { waiters[id] = c }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.waiters.removeValue(forKey: id)?.resume() }
        }
    }
}
