import Foundation

/// One terminal block of the sample: its program, its screen (both made at first need), its
/// size and owner, and the data sockets that stream it.
///
/// Its ticker, the only repeating work in the sample, runs only while a data socket is open
/// and the program has something to animate, at `tickInterval`.
@MainActor
final class SamplePane {
    let id: String
    private weak var world: SampleWorld?
    /// The folder its program was started in.
    private let started: String
    private var make: (() -> SampleProgram)?
    private var made: SampleProgram?
    private var drawn: SampleScreen?

    /// The size the pane has with no owner, from its place in its window.
    var natural = (cols: 80, rows: 24)
    /// The client whose size the pane follows (`session.own_block`).
    private(set) var owner: String?
    /// The sizes clients asked for (`terminal.resize`), by client: an owner's applies at once,
    /// another's when it becomes the owner.
    private var asked: [String: (cols: Int, rows: Int)] = [:]
    private(set) var sockets: [SampleDataSocket] = []
    private var ticker: Task<Void, Never>?
    private var settle: Task<Void, Never>?
    /// Counts the output sent, so a screen read can tell whether output went by after it.
    private var sent = 0
    /// What was last reported in events: the status, title and process.
    private var reported: (status: SampleStatus?, title: String, process: String)?
    /// When the status was last reported (`updated_at`).
    private var statusAt = SamplePane.now()

    /// A tick every tenth of a second at most (`SampleWorld.timeScale` shortens it in tests).
    static let tickInterval = 0.1

    init(id: String, world: SampleWorld, cwd: String, program: @escaping () -> SampleProgram) {
        self.id = id
        self.world = world
        started = cwd
        make = program
    }

    var program: SampleProgram {
        if let made { return made }
        let p = make!()
        make = nil
        made = p
        reported = (p.status, p.title, p.process)
        return p
    }

    /// The screen, drawn by the program the first time it is asked for.
    var screen: SampleScreen {
        if let drawn { return drawn }
        let s = SampleScreen(cols: size.cols, rows: size.rows)
        drawn = s
        program.start(s)
        // The first drawing is in the screen's state; nobody streams it yet.
        _ = s.takeOutput()
        return s
    }

    var size: (cols: Int, rows: Int) { owner.flatMap { asked[$0] } ?? natural }
    var isStreaming: Bool { !sockets.isEmpty }
    var isTicking: Bool { ticker != nil || settle != nil }

    // MARK: Reading

    var title: String { program.title }
    var process: String { program.process }
    var statusRecord: JSONObject? { program.status?.record(at: statusAt) }
    /// The folder the program is in now, as a `~` path: a shell moves with `cd`.
    var cwd: String { (program as? SampleShell)?.cwd ?? started }

    private static func now() -> String { Date().ISO8601Format(.init(includingFractionalSeconds: true)) }

    // MARK: Input

    /// Typed text. With no data socket open, a script it starts plays to its end at once: no
    /// timer runs for a pane nobody sees.
    func type(_ text: String) {
        program.input(SampleKey.parse(text), screen)
        if !isStreaming {
            var n = 0
            while program.animating, n < 10_000 {
                program.tick(screen)
                n += 1
            }
        }
        changed()
        updateTicker()
    }

    func clear() {
        program.clear(screen)
        changed()
    }

    /// The program changed: its status, title or process go out as events, and its output
    /// waits for `flush()`.
    private func changed() {
        world?.markDirty(self)
        let now = (status: program.status, title: program.title, process: program.process)
        guard let before = reported else {
            reported = now
            return
        }
        reported = now
        if now.status != before.status, let st = now.status {
            statusAt = Self.now()
            world?.blockEvent(self, "program_status_changed", ["id": SampleStatus.recordID, "record": st.record(at: statusAt)])
        }
        if now.title != before.title { world?.blockEvent(self, "title_changed", ["title": now.title]) }
        if now.process != before.process {
            world?.blockEvent(self, "process_changed", ["foreground": SampleWorld.foreground(now.process, pane: id)])
        }
    }

    /// Sends what the screen wrote to every open socket. With none, it is dropped: the screen
    /// holds the state, and a socket that opens later reads it (`terminal.format`).
    func flush() {
        guard let drawn else { return }
        let bytes = drawn.takeOutput()
        guard !bytes.isEmpty, !sockets.isEmpty else { return }
        sent += 1
        world?.trace?("output \(id)")
        for s in sockets { s.deliver(bytes) }
    }

    // MARK: Size and owner

    /// The resize message every socket of this pane gets, in its own nonce.
    private var resizeMessage: JSONObject {
        var m: JSONObject = ["type": "resize", "cols": size.cols, "rows": size.rows]
        if let owner { m["owner"] = owner }
        return m
    }

    /// Applies a change of size: the screen takes it and is drawn again, after the resize
    /// message. `echo`: send the message even if the size is the same (the owner's resize).
    private func resized(from old: (cols: Int, rows: Int), echo: Bool) {
        let new = size
        let changedSize = new != old
        guard changedSize || echo else { return }
        guard let drawn else {
            for s in sockets { s.message(resizeMessage) }
            return
        }
        flush()
        if changedSize { drawn.resize(cols: new.cols, rows: new.rows) }
        for s in sockets { s.message(resizeMessage) }
        if changedSize { drawn.redraw() }
        world?.markDirty(self)
    }

    /// A new place in the window: the size without an owner.
    func setNatural(cols: Int, rows: Int) {
        let old = size
        natural = (max(cols, 20), max(rows, 6))
        resized(from: old, echo: false)
    }

    /// `terminal.resize` from `client`. Kept for later unless `client` owns the pane.
    func resize(cols: Int, rows: Int, by client: String) {
        let old = size
        asked[client] = (max(cols, 2), max(rows, 2))
        guard owner == client else { return }
        resized(from: old, echo: true)
    }

    /// `own_block` (take): `client` decides the size from now on. Returns the owner before.
    @discardableResult
    func own(by client: String) -> String? {
        let previous = owner, old = size
        owner = client
        resized(from: old, echo: asked[client] != nil)
        return previous
    }

    /// The owner gives the pane up, or leaves: it goes back to its own size.
    func disown(by client: String) -> Bool {
        guard owner == client else { return false }
        let old = size
        owner = nil
        resized(from: old, echo: true)
        return true
    }

    func forget(client: String) { asked[client] = nil }

    // MARK: Streams

    /// A data socket was welcomed: it gets the size, then what changes from now on. The screen
    /// comes from `terminal.format`, as for a stream with no snapshot.
    func attach(_ socket: SampleDataSocket) {
        sockets.append(socket)
        socket.message(resizeMessage)
        scheduleSettle()
        updateTicker()
    }

    func detach(_ socket: SampleDataSocket) {
        sockets.removeAll { $0 === socket }
        if sockets.isEmpty { stopTicking() }
    }

    /// Ends every stream of the pane with `code` (4000: the pane closed).
    func closeStreams(code: Int) {
        let all = sockets
        sockets = []
        stopTicking()
        for s in all { s.serverClose(code: code) }
    }

    func stopTicking() {
        ticker?.cancel()
        ticker = nil
        settle?.cancel()
        settle = nil
    }

    /// `terminal.format` read the screen. Output that leaves before the reader has its answer
    /// may be dropped by it, so if any went out by the time it has settled, the whole screen is
    /// drawn again then. One wait, not a timer, and only while a socket is open.
    func screenRead() { scheduleSettle() }

    private func scheduleSettle() {
        guard isStreaming, let world else { return }
        settle?.cancel()
        let mark = sent
        settle = Task { [weak self] in
            await world.sleep(seconds: 0.3)
            guard let self, !Task.isCancelled else { return }
            self.settle = nil
            guard self.sent != mark, self.isStreaming, let drawn = self.drawn else { return }
            drawn.redraw()
            self.flush()
        }
    }

    private func updateTicker() {
        guard ticker == nil, isStreaming, program.animating, let world else { return }
        tickers += 1
        let serial = tickers
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                await world.sleep(seconds: Self.tickInterval)
                guard !Task.isCancelled, let self, self.isStreaming, self.program.animating else { break }
                self.program.tick(self.screen)
                self.changed()
                world.flushDirty()
            }
            // A ticker that was stopped may end after a newer one began.
            if let self, self.tickers == serial { self.ticker = nil }
        }
    }

    /// Counts the tickers started, so an old one that ends leaves a newer one alone.
    private var tickers = 0
}
