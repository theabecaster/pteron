import Foundation

/// One step of a Ghostty snapshot (`GHOSTSNP`) on its way from the stream to whatever restores it.
/// A snapshot is `begin`, `bytes` one or more times, `ready` once among them, then `end`.
public enum GhosttySnapshotPart {
    /// A snapshot starts. Anything left of an earlier, unfinished one is to be thrown away.
    case begin
    /// The snapshot's next bytes, in order. The buffer is only valid during the call.
    case bytes(UnsafeBufferPointer<UInt8>)
    /// The bytes so far end exactly after the READY record: they hold the screen, the modes and
    /// unfinished input, enough for `ghostty_snapshot_decoder_ready()`. Older history follows.
    case ready
    /// No more bytes. `complete` is true when the bytes ended exactly after the FINISH record, and
    /// false when the snapshot was cut short or grew past the limit and can't be restored.
    case end(complete: Bool)
}

/// Splits Rex's own APC messages (`ESC _ rex1;<nonce>;<json> ESC \`) out of a terminal stream,
/// and drops the leading Ghostty snapshot (everything before the first Rex message).
/// Output and messages are reported in stream order, so a resize applies exactly where the server
/// put it. Output is handed out as views into the received chunk, without copying.
///
/// With `passesSnapshot`, the leading snapshot is passed on instead of dropped, as
/// `GhosttySnapshotPart`s, all of them before the first message and before any output. Its bytes
/// are views into the received chunks too: the filter keeps none of them, so a restore can start
/// while the history is still arriving. (Only a 10-byte header cut by a chunk boundary is joined.)
///
/// Where the snapshot ends comes from its own framing, not from the first Rex message. Ghostty's
/// snapshot guide gives the layout: a 10-byte envelope (`GHOSTSNP`, then a u16 version), then
/// records of `tag u16 | payload_len u32 | CRC32C u32 | payload`, all little-endian, with an empty
/// READY record (tag 5) after the renderable state and an empty FINISH record (tag 6) at the end.
/// "Bytes after FINISH belong to the containing transport."
/// Walking the record lengths is exact, needs no scan of the payload, and can't be fooled by
/// payload bytes: a CONTINUATION record holds unfinished program input verbatim, which may be the
/// start of an APC. (A program can't guess the 64-bit nonce, so the marker scan is safe in
/// practice too; the framing is simply the stronger and cheaper test.) CRCs are left to the
/// decoder.
///
/// The snapshot ends with `end(complete: false)`, and the filter goes back to dropping everything
/// before the first Rex message, in these cases: the stream doesn't start with a version 1
/// envelope (then there is no `begin` either); a record is longer than `recordLimit` or would
/// take the snapshot past `snapshotLimit` (known from the record's header, before its payload);
/// or a Rex message starts where a record should (a snapshot cut short has no FINISH).
///
/// The framing is only trusted while someone restores the snapshot. A wrong length in a damaged
/// record would make the filter take what follows, Rex messages included, for payload. So when
/// `snapshot` returns false, or `abandonSnapshot()` is called, the filter stops walking records
/// at once and scans for the first Rex message again. The record limit bounds what a wrong length
/// can take before that.
public struct APCFilter {
    /// The largest snapshot passed on, in bytes. The filter holds none of it; the limit protects
    /// whoever restores it.
    public static let defaultSnapshotLimit = 16 << 20
    /// The longest record payload accepted. The format has no limit of its own (the length is a
    /// u32). Real records are far smaller: a page is a few KB, READY and FINISH are empty, and
    /// only unfinished input (the decoder's default limit is 65 MiB) and the pixels of a Kitty
    /// image can grow. A larger record is treated as damage.
    public static let defaultRecordLimit = 8 << 20

    private let marker: [UInt8]
    public private(set) var skippingSnapshot = true
    /// The start of a message split across chunks.
    private var pending: [UInt8] = []

    // Snapshot framing.
    private var inSnapshot: Bool
    private let snapshotLimit: Int
    private let recordLimit: Int
    /// True until the envelope has been read.
    private var atEnvelope = true
    /// Bytes of the current record's payload still to come.
    private var need = 0
    /// What the current record's end means.
    private var recordEnd = RecordEnd.nothing
    /// The snapshot's length so far, counting the current record in full.
    private var snapshotBytes = 0
    /// A header cut by a chunk boundary, held until it is whole and checked.
    private var header: [UInt8] = []

    private enum RecordEnd { case nothing, ready, finish }
    private static let headerSize = 10  // the envelope and a record header are both 10 bytes
    private static let magic = Array("GHOSTSNP".utf8)
    private static let version: UInt16 = 1
    private static let readyTag: UInt16 = 5
    private static let finishTag: UInt16 = 6

    public init(nonce: UInt64, passesSnapshot: Bool = false, snapshotLimit: Int = APCFilter.defaultSnapshotLimit,
                recordLimit: Int = APCFilter.defaultRecordLimit) {
        marker = Array("\u{1b}_rex1;\(nonce);".utf8)
        inSnapshot = passesSnapshot
        self.snapshotLimit = snapshotLimit
        self.recordLimit = recordLimit
    }

    /// Stops passing the snapshot on, without an `end`: what is left of it is dropped by scanning
    /// for the first Rex message, as when snapshots aren't passed at all.
    public mutating func abandonSnapshot() {
        guard inSnapshot else { return }
        inSnapshot = false
        pending = header
        header = []
    }

    /// `snapshot` is only called by a filter made with `passesSnapshot`. Returning false from it
    /// abandons the snapshot: no more parts follow.
    public mutating func process(_ chunk: Data,
                                 snapshot: (GhosttySnapshotPart) -> Bool = { _ in true },
                          output: (UnsafeBufferPointer<UInt8>) -> Void,
                          message: (JSONObject) -> Void) {
        if inSnapshot {
            chunk.withUnsafeBytes { raw in
                let buf = raw.bindMemory(to: UInt8.self)
                let used = passSnapshot(buf, snapshot: snapshot)
                guard used < buf.count else { return }
                // What follows the snapshot in this chunk is scanned in place.
                let rest = UnsafeBufferPointer(rebasing: buf[used...])
                if pending.isEmpty {
                    scan(rest, output: output, message: message)
                } else {
                    var data = pending
                    pending = []
                    data.append(contentsOf: rest)
                    data.withUnsafeBufferPointer { scan($0, output: output, message: message) }
                }
            }
            return
        }
        if pending.isEmpty {
            chunk.withUnsafeBytes { raw in
                scan(raw.bindMemory(to: UInt8.self), output: output, message: message)
            }
        } else {
            var data = pending
            pending = []
            data.append(contentsOf: chunk)
            data.withUnsafeBufferPointer { scan($0, output: output, message: message) }
        }
    }

    /// Passes on the snapshot bytes at the front of `buf`, walking the records.
    /// Returns how many bytes of `buf` belonged to the snapshot; it is over if any are left.
    private mutating func passSnapshot(_ buf: UnsafeBufferPointer<UInt8>, snapshot: (GhosttySnapshotPart) -> Bool) -> Int {
        guard let base = buf.baseAddress else { return 0 }
        let n = buf.count
        var off = 0
        var sent = 0  // bytes of `buf` before this have been passed on
        /// Passes on the bytes up to `to`. False if the snapshot was refused.
        func flush(_ to: Int) -> Bool {
            defer { sent = to }
            return to > sent ? snapshot(.bytes(UnsafeBufferPointer(rebasing: buf[sent..<to]))) : true
        }
        // After a refusal the framing is no longer trusted: the bytes from `off` on, which may
        // not be what the record lengths say, are scanned for the first Rex message.
        while true {
            if need > 0 {
                let take = min(need, n - off)
                off += take
                need -= take
                if need > 0 { break }
            }
            // A record has just ended.
            switch recordEnd {
            case .nothing: break
            case .ready:
                recordEnd = .nothing
                guard flush(off), snapshot(.ready) else { inSnapshot = false; return off }
            case .finish:
                // Everything after FINISH is the stream.
                let passed = flush(off)
                inSnapshot = false
                skippingSnapshot = false
                if passed { _ = snapshot(.end(complete: true)) }
                return off
            }
            // The next header: read in place when this chunk has all of it, joined otherwise.
            // Its bytes are passed on only once it has been checked.
            if header.isEmpty, n - off >= Self.headerSize {
                let wasEnvelope = atEnvelope
                guard let payload = readHeader(base + off) else {
                    // The bytes from here on are scanned as the old path would.
                    let passed = flush(off)
                    inSnapshot = false
                    if passed { _ = snapshot(.end(complete: false)) }
                    return off
                }
                if wasEnvelope, !snapshot(.begin) { inSnapshot = false; return off }
                off += Self.headerSize
                need = payload
            } else {
                guard flush(off) else { inSnapshot = false; return off }
                let take = min(Self.headerSize - header.count, n - off)
                header.append(contentsOf: UnsafeBufferPointer(rebasing: buf[off..<off + take]))
                off += take
                sent = off
                if header.count < Self.headerSize { return off }
                let wasEnvelope = atEnvelope
                let held = header
                header.removeAll(keepingCapacity: true)
                let payload = held.withUnsafeBufferPointer { readHeader($0.baseAddress!) }
                guard let payload else {
                    pending = held
                    inSnapshot = false
                    _ = snapshot(.end(complete: false))
                    return off
                }
                if wasEnvelope, !snapshot(.begin) { inSnapshot = false; pending = held; return off }
                guard held.withUnsafeBufferPointer({ snapshot(.bytes($0)) }) else { inSnapshot = false; return off }
                need = payload
            }
        }
        if !flush(off) { inSnapshot = false }
        return off
    }

    /// Checks the 10 bytes at `p` as the envelope or a record header. Returns the payload length
    /// that follows, or nil if the snapshot can't go on from here.
    private mutating func readHeader(_ p: UnsafePointer<UInt8>) -> Int? {
        if atEnvelope {
            guard memcmp(p, Self.magic, Self.magic.count) == 0,
                  UInt16(p[8]) | UInt16(p[9]) << 8 == Self.version else { return nil }
            atEnvelope = false
            snapshotBytes = Self.headerSize
            return 0
        }
        // A Rex message where a record should start: the snapshot was cut short.
        if memcmp(p, marker, min(Self.headerSize, marker.count)) == 0 { return nil }
        let tag = UInt16(p[0]) | UInt16(p[1]) << 8
        let len = Int(p[2]) | Int(p[3]) << 8 | Int(p[4]) << 16 | Int(p[5]) << 24
        snapshotBytes += Self.headerSize + len
        if len > recordLimit || snapshotBytes > snapshotLimit { return nil }
        recordEnd = tag == Self.finishTag ? .finish : tag == Self.readyTag ? .ready : .nothing
        return len
    }

    private mutating func scan(_ buf: UnsafeBufferPointer<UInt8>,
                               output: (UnsafeBufferPointer<UInt8>) -> Void,
                               message: (JSONObject) -> Void) {
        guard let base = buf.baseAddress, !buf.isEmpty else { return }
        let n = buf.count
        let m = marker.count
        var cursor = 0  // start of bytes not yet emitted/dropped
        var i = 0
        while i < n {
            // Jump to the next ESC.
            guard let hit = memchr(base + i, 0x1b, n - i) else { break }
            i = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
            let remain = n - i
            let isMarker = marker.withUnsafeBufferPointer { mk in
                memcmp(base + i, mk.baseAddress!, min(remain, m)) == 0
            }
            guard isMarker else { i += 1; continue }
            if remain < m {
                // A marker may continue in the next chunk.
                if i > cursor, !skippingSnapshot { output(UnsafeBufferPointer(rebasing: buf[cursor..<i])) }
                pending = Array(buf[i..<n])
                return
            }
            // Find ST (ESC \) after the JSON.
            var end = -1
            var j = i + m
            while j + 1 < n, let e = memchr(base + j, 0x1b, n - j - 1) {
                let k = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(e))
                if base[k + 1] == 0x5c { end = k; break }
                j = k + 1
            }
            if i > cursor, !skippingSnapshot { output(UnsafeBufferPointer(rebasing: buf[cursor..<i])) }
            if end < 0 {
                pending = Array(buf[i..<n])
                if pending.count > 4 * 1024 * 1024 { pending.removeAll() }  // malformed; give up
                return
            }
            if let msg = JSONCodec.decode(Data(bytes: base + i + m, count: end - i - m)) { message(msg) }
            skippingSnapshot = false
            i = end + 2
            cursor = i
        }
        if !skippingSnapshot, n > cursor { output(UnsafeBufferPointer(rebasing: buf[cursor..<n])) }
    }
}

public protocol TerminalSink: AnyObject {
    /// Clears the terminal and sets the server's grid; `streamSnapshot` follows. Only after a
    /// Ghostty snapshot could not be restored.
    @MainActor func streamReset(cols: Int, rows: Int)
    /// The screen and scrollback as escape sequences, applied at once: the fallback for a
    /// Ghostty snapshot that could not be restored.
    @MainActor func streamSnapshot(_ text: String)
    /// The whole terminal as a Ghostty snapshot (`GHOSTSNP`), in parts as it arrives, at the
    /// start of every fresh stream. The parts come in this order: `begin`;
    /// `bytes` as often as chunks arrive; `ready` once, right after the bytes that end the READY
    /// record; more `bytes` (older history); `end`.
    ///
    /// The snapshot replaces everything: screen, scrollback, modes and the grid size (the restore
    /// makes a new terminal). No `streamReset` comes first, so at `begin` the sink drops output it
    /// still has queued, and anything left of an earlier snapshot that never got its `end`.
    /// Nothing else is sent between `begin` and `end`. The server's size and owner follow `end`
    /// in `streamResized`.
    ///
    /// A sink can show the terminal at `ready` (`ghostty_snapshot_decoder_ready()` on the bytes so
    /// far), before a long history has come down the wire, or just join the bytes and decode them
    /// at `end(complete: true)`.
    ///
    /// Return false from any part if the snapshot can't be restored. The sink then gets no more
    /// parts of it; once the snapshot's bytes have gone by, the stream sends `streamReset`,
    /// `streamResized` and `streamSnapshot` (from `terminal.format`) instead, as it does after
    /// `end(complete: false)`. If a restore fails after `end`, call `snapshotRestoreFailed(of:)`.
    ///
    /// The bytes are borrowed views of the received chunks. The filter copies nothing, and the
    /// sink makes the one copy a restore needs: into the buffer its decoder reads, which has to
    /// outlive the call anyway. One array at the end would cost the same copy and hide `ready`;
    /// `Data` would add an allocation per chunk.
    @MainActor func streamGhosttySnapshot(_ part: GhosttySnapshotPart) -> Bool
    /// Live program output. The buffer is only valid during the call.
    @MainActor func streamFeed(_ bytes: UnsafeBufferPointer<UInt8>)
    @MainActor func streamResized(cols: Int, rows: Int, owner: String?)
    @MainActor func streamTheme(_ theme: JSONObject)
    @MainActor func streamExited(code: Int?)
    @MainActor func streamStatus(_ status: TerminalStream.Status)
    /// The catch-up fence went up or came down (`TerminalStream.isFenced`). While it is up the
    /// screen may be behind the program, and typed input is held, not sent. `screen` is false
    /// when it goes up over a pane that has shown nothing yet.
    @MainActor func streamFence(_ up: Bool, screen: Bool)
    /// Calls `done` once everything passed to the sink so far has been parsed into the screen.
    /// A sink that parses as it is fed calls it at once.
    @MainActor func streamWhenParsed(_ done: @escaping @MainActor () -> Void)
    /// The pane is on screen for the first time and its screen is current, behind the fence. Shows that screen and calls
    /// `done` once it is on the display. A sink that isn't drawn calls it when it is, or never.
    @MainActor func streamPresents(_ done: @escaping @MainActor () -> Void)
    /// Whether the screen as parsed, its cursor and the modes that shape typed keys are the ones
    /// on show when the fence went up, which the sink kept on show. Asked once as the fence
    /// comes down with keys held over a screen that changed meanwhile: they go only if true.
    @MainActor func streamShowsScreenItHeld() -> Bool
}

public extension TerminalSink {
    @MainActor func streamFence(_ up: Bool, screen: Bool) {}
    @MainActor func streamWhenParsed(_ done: @escaping @MainActor () -> Void) { done() }
    @MainActor func streamPresents(_ done: @escaping @MainActor () -> Void) { done() }
    @MainActor func streamShowsScreenItHeld() -> Bool { false }
}

/// Streams one terminal block's output over `GET /api/data` (subprotocol rex.data.terminal.v1)
/// and sends typed input back over the control connection.
///
/// What the sink sees, after `streamStatus(.connecting)` and `streamStatus(.live)`:
///
/// - On a fresh stream (HELLO: `start()`, `restart()`, `resync()`, or a reconnect that could
///   not resume): `streamGhosttySnapshot` with `begin`, `bytes`…,
///   `ready`, `bytes`…, `end(complete: true)`; then `streamResized` from the `resize` message that
///   follows the snapshot, then `streamTheme` if the server sends one, then `streamFeed` and
///   messages in stream order. There is no `streamReset`, and nothing is fed between `.live` and
///   the snapshot's `end`. Until `begin` the sink keeps showing what it had.
/// - On a resume (RESUME): `streamStatus(.reconnecting)`, `streamStatus(.live)`, then
///   the stream goes on from the first byte not yet received, which may be in the middle of the
///   snapshot (the fence then stays up until its end). No reset and no new snapshot.
/// - If the Ghostty snapshot can't be used (the sink returns false for a part, the snapshot ends
///   with `end(complete: false)` or never begins, or `snapshotRestoreFailed(of:)` is called): the
///   data stream stays open. Once the snapshot's bytes have gone by, the stream's output is
///   dropped while `terminal.size` and `terminal.format` are read, then come `streamReset`,
///   `streamResized`, `streamSnapshot`, and output again. Messages (`streamResized` and the
///   others) still arrive meanwhile. From then on this stream uses no snapshots
///   (`ghosttySnapshotFailed`): a fresh start sends `streamReset`, `streamResized` and
///   `streamSnapshot` (from `terminal.format`) before `.live`, then `streamFeed` and messages in
///   stream order, and `resync()` reads the screen the same way.
///
/// Backpressure. `pauseReading()` stops the stream from asking its data socket for more, so
/// output piles up at the server (which holds a bounded buffer and drops the stream past it:
/// close 1013, then a fresh start with a snapshot) instead of in the sink. `resumeReading()`
/// goes on with the next message, in order. Control messages and input are not affected.
///
/// Reconnecting. `RexControl` is the only thing that retries a lost connection. The stream:
///
/// - When its data socket drops, sends one RESUME after `resumeDelay`, if the server can still
///   have the stream (`canResume`). A RESUME needs no ticket, but waits for the control
///   connection like every socket to the host (`mayOpen`).
/// - If that fails, or can't be tried, makes a fresh start (ticket, HELLO), which needs the control
///   connection. Without one it does nothing but wait (`waitingForControl`), showing
///   `.reconnecting`; `RexControl` tells it when it is connected again (`observeConnected`), and
///   it then makes exactly one start: a RESUME if the server still keeps the stream, else a fresh
///   one.
/// - If a fresh start fails although the control connection is up (the server refused the ticket
///   or the HELLO, the data socket failed), tries again after `retryDelays`: 3 s, doubling, at most
///   30 s, back to 3 s after the next WELCOME. It reports `.failed` meanwhile.
///
/// `stop()` and `restart()` end whatever was waiting: every wait checks `gen` when it wakes.
///
/// What the person sees is either current or it isn't, and `isCurrent` alone says so, which the one
/// gate to the socket asks (`mayLeave`). A stream that is over is never current. For the rest:
/// - the fence (`CatchUpFence`). `raiseFence` puts it up at each boundary (a start, a drop, a wake, a
///   restart, a lost control connection that is back, a frame that the host keeps while the app is away),
///   its own conditions take it down;
/// - the check (`SocketCheck`): the question to the data socket, whose pong is the fence's arrival. `ask`
///   begins it or puts a new question in its place, and the pong, the socket's end or its own end is its end;
/// - the control connection.
/// While it isn't, what is typed waits in the input queue as one batch, over the screen that `show` kept
/// still. The batch leaves whole, once and in order, over the same screen, or `dropWaiting` ends it whole
/// with one notice: at its deadline (`armWait`), as the screen visibly changes, with a refused action, a lost
/// client, a park. Everything else is refused at once.
@MainActor
public final class TerminalStream {
    public enum Status: Equatable { case connecting, live, reconnecting, ended(String), failed(String) }

    /// The most scrollback (bytes of escape sequences) a snapshot reads; older history is skipped.
    public static let snapshotLimit = 1 << 20

    public let control: RexControl
    /// `control`, or a fake in tests. Everything the stream does on the control connection goes
    /// through here.
    private let link: any StreamLink
    /// The session the stream is opened through. It changes only when the pane's tab moves to
    /// another session (`moved(to:)`).
    public private(set) var sessionID: String
    public let blockID: String
    /// The creator that made the block: it decides how the pane's methods are called (`BlockCall`).
    public let creator: String
    public weak var sink: TerminalSink?
    /// Called when a key-bound server action fails, or when typed input was dropped because the
    /// connection broke while it was being sent (see `send`). The app words it (`Notice`).
    public var onActionFailed: (@MainActor (Notice) -> Void)?
    /// This pane, which is no shell, copied text (`clipboard_written`). A shell's copy is in its
    /// output (OSC 52), which the client's own terminal reads.
    public var onCopied: (@MainActor (String) -> Void)?

    /// What went wrong with input or an action, for the app to put in words. RexKit holds no
    /// user-facing text: it says what happened, and the app says it to the user.
    public enum Notice: Equatable, Sendable {
        /// The catch-up fence dropped input: the pane changed under it.
        case paneChanged
        /// The fence dropped input: the stream was not back in time, or the pane had no screen.
        case stillReconnecting
        /// Typed input was sent and the connection broke before the answer: it may have arrived.
        case inputLost
        /// An action never left this client. `title` is the name the caller gave, if any.
        case actionNotSent(action: String, title: String?)
        /// An action was sent and the connection broke before the answer: it may have run.
        case actionLost(action: String, title: String?)
        /// The server refused an action, with its error's code.
        case actionRefused(action: String, title: String?, code: String)
    }

    /// Called each time the server has answered a write of typed text. For measuring.
    public var onWritten: (@MainActor () -> Void)?

    public private(set) var serverCols = 80
    public private(set) var serverRows = 24
    public private(set) var owner: String?
    /// The pane's cell size as its program is told it, from the newest size the server sent;
    /// nil when the server didn't say.
    public private(set) var cellPixels: CellPixels?
    private var ws: (any StreamSocket)? {
        // A check is about the socket it pinged, and so is what its pongs took.
        didSet {
            check = nil
            shortest = nil
            endSilenceWatch()
        }
    }
    /// Counts starts and stops. Work begun under an older value is stale and must do nothing.
    private(set) var gen = 0
    private var filter: APCFilter?
    /// True while a chunk is being split: the filter is in use and can't be changed.
    private var consuming = false
    /// The latest WELCOME's reconnect token; nil once the server can't resume the stream.
    private var token: [UInt8]?
    private var nonce: UInt64 = 0
    private var received: UInt64 = 0
    private var stopped = false
    /// The server closed the pane. Lasts until the stream starts again.
    private var closed = false
    private var isOver: Bool { stopped || closed }
    /// Parked (`park()`): stopped, with what a RESUME needs kept.
    public private(set) var isParked = false
    /// The pane's tab is moving to another session (`expectMove()`): a drop of the data socket
    /// waits for the move's end instead of ending the stream or resuming it.
    public private(set) var isMoving = false
    /// The close code of a drop that came while moving, for `moveFailed()` to go on from.
    private var dropWhileMoving: Int?
    /// Whether the server can move a pane's tab to another session (revision 22): then a close
    /// may be another client's move, and waits `closeHold` for word of it. Set by the app.
    public var closesMayBeMoves: @MainActor () -> Bool = { false }
    /// How long a close (status 4000) waits, with the screen kept behind the fence, for word
    /// that the pane's tab moved (`expectMove()`, `moved(to:)`) before the pane ends. A backstop:
    /// the app's own word (the views, a `window_created`) normally comes first and decides.
    public static let closeHold: Duration = .milliseconds(800)
    /// The moving state is a close's wait (`closeHold`), not a move the app was told of.
    private var closeHeld = false
    /// True from a WELCOME until the socket drops or the stream is stopped or restarted.
    private var live = false
    /// The data socket is up and has been welcomed: what the stream last said of the pane (its
    /// size) is the server's latest word. False from a drop, a park or a restart on.
    public var isLive: Bool { live }
    /// How long the server keeps a dropped stream for a RESUME (from the WELCOME).
    private var resumeWindow: Duration = .zero
    /// When the data socket dropped.
    private var droppedAt: ContinuousClock.Instant?
    /// A start is owed as soon as the control connection is back. (Internal for tests.)
    private(set) var waitingForControl = false
    /// Counts the control connection's connects, to tell a start that failed on an old connection.
    private var connectEpoch = 0
    /// Fresh starts that failed in a row with the control connection up; indexes `retryDelays`.
    private var failedStarts = 0
    /// True while a resync reads the screen; stream output is dropped meanwhile.
    private var resyncing = false
    /// A RESUME owes the sink a screen read: the stream was parked or dropped while a resync
    /// read the screen, so the output dropped for it is in no screen the sink has, or a restore
    /// failed with no live stream to read beside. A fresh start draws the screen anyway.
    private var owesScreenRead = false
    private var resyncSeq = 0
    /// True between `pauseReading()` and `resumeReading()`.
    public private(set) var readingPaused = false
    /// The receive loop, waiting to be allowed its next read.
    private var readWaiter: CheckedContinuation<Void, Never>?

    /// True once a Ghostty snapshot could not be restored. The stream then reads the screen with
    /// `terminal.format` for the rest of its life. Until then the terminal is restored from the
    /// snapshot that starts every fresh data stream: no `terminal.size`, `terminal.format` and
    /// `blob_read` round trips. Rex itself can skip or repeat lines when a stream opens while the
    /// program floods it.
    public private(set) var ghosttySnapshotFailed = false
    /// Where a fresh stream's snapshot stands: expected, being passed to the sink, or going by
    /// unused (the old path takes over at the first Rex message, which follows the snapshot).
    private enum SnapshotState { case none, awaiting, restoring, refused }
    private var snapshotState = SnapshotState.none {
        // Its watch sleeps for long: typed text needs one that looks sooner.
        didSet { if snapshotState == .none, oldValue != .none { endSilenceWatch() } }
    }
    /// Which stream's snapshot a restore's result belongs to. A RESUME goes on with the same one.
    public private(set) var snapshotSerial = 0
    /// Counts the screens given to the sink (`screenGiven`).
    private var screensGiven = 0
    /// The latest one, while the sink may still be decoding or parsing it. It outlives a park.
    private var decoding: Int?

    /// The pane has yet to be given its first screen: from a fresh start until its snapshot can be drawn
    /// (READY) or its text is read, also over a RESUME that goes on with that snapshot.
    public private(set) var owesFirstScreen = false

    /// The pane's whole history is on its way, or about to be asked for.
    public var loadsHistory: Bool { !isOver && (owesFirstScreen || snapshotState != .none) }

    /// The pane came on screen, new or back from the park, and starts fresh: called in the turn it dials, before that.
    public var onOpening: (@MainActor () -> Void)?
    private var isOpening = false

    /// The pane is on screen. A pane that streams unseen sets it false: its starts take a turn, behind the panes on
    /// screen (`SnapshotTurns`). A pane on screen never waits, so one that comes on
    /// screen while it waits its turn gives the place up and starts now.
    public var isOnScreen = true {
        didSet {
            guard isOnScreen, !oldValue, let turn = snapshotTurn, !control.snapshotTurns.holds(turn) else { return }
            endSnapshotTurn()
        }
    }

    /// The pane was on screen at least once. Before that it was only loaded (`startUnseen`): nothing that is meant for
    /// a person's screen counts for it, nothing leaves for its program, and its stream repairs nothing by itself.
    public private(set) var wasShown = true
    /// The stream of a pane nobody has seen ended, for whatever reason: the socket, the server's no, a snapshot that
    /// can't be restored, a connection that isn't there. It is parked. Told in a turn of its own.
    public var onUnseenEnded: (@MainActor () -> Void)?

    /// Starts the stream of a pane that was never on screen.
    public func startUnseen() {
        wasShown = false
        isOnScreen = false
        begin()
    }

    /// The pane is on screen for the first time, or again before that first showing was over (`isFirstShowing`). Nobody
    /// has seen its screen, and its socket may have died unseen. So nothing typed is taken, Ctrl-C included, until
    /// the pong to a ping of this moment is in, the claim is over and the sink has put the screen on the display.
    public func firstShown() {
        wasShown = true
        isOnScreen = true
        fence.showsFirst()
        // Starting or unparking raises it.
        guard !stopped else { return }
        raiseFence()
        arriveIfCurrent()
    }

    /// The pane was shown, and its first showing isn't over.
    public var isFirstShowing: Bool { fence.isFirstShowing }

    /// What would go on by itself under a person's eyes ends here for a pane nobody has seen.
    private func unseenEnds() -> Bool {
        guard !wasShown else { return false }
        park()
        Task { [weak self] in
            guard let self, !self.wasShown, self.stopped else { return }
            self.onUnseenEnded?()
        }
        return true
    }

    /// Parked, and the server can still go on with the stream where it stopped.
    public var canGoOn: Bool { isParked && canResume && clientSurvives }

    /// This stream's place among the starts of its host's panes off screen: waiting, or holding the
    /// turn until its snapshot ends or its RESUME is answered. Nil whenever no such start is under way.
    private var snapshotTurn: SnapshotTurns.Turn?

    /// Gives the turn back, if this stream has one. Called wherever a start ends or is
    /// given up: the snapshot's end or failure, a RESUME's answer, a failed start, `stop()`, `park()`,
    /// `restart()`, a newer start, a dropped socket, a dead host and the background.
    private func endSnapshotTurn() {
        guard let turn = snapshotTurn else { return }
        snapshotTurn = nil
        control.snapshotTurns.give(turn)
    }

    /// Waits for this stream's turn. False when nothing is to follow: the stream moved on meanwhile, or the host may not
    /// be asked now and the stream waits for that. Whatever moved it on gave the turn back. A pane that came on
    /// screen gave its place up and goes on.
    private func takesTurn(gen myGen: Int) async -> Bool {
        let turn = SnapshotTurns.Turn()
        snapshotTurn = turn
        await control.snapshotTurns.take(turn)
        guard myGen == gen, !stopped else { return false }
        if mayOpen { return true }
        endSnapshotTurn()
        waitForControl()
        return false
    }

    /// On screen, and not showing what its program shows: the starts off screen wait for it.
    var isBehindOnScreen: Bool { isOnScreen && !isOver && !isCurrent }
    private var usesGhosttySnapshot: Bool { !ghosttySnapshotFailed }

    /// The server refused the HELLO or RESUME (REJECT).
    struct Refused: LocalizedError {
        let reason: UInt8
        var errorDescription: String? { "stream refused (reason \(reason)) (client)" }
    }
    /// REJECT 0x02: this client still has a connection to the terminal. After `restart()` that is
    /// the old socket, whose close the server hasn't handled yet; it is gone moments later.
    static let busyReason: UInt8 = 0x02
    static let busyRetryLimit = 6
    static let busyRetryDelay: UInt64 = 50_000_000
    /// Whether a refused HELLO is worth another try right away, with a new ticket.
    static func retriesHello(reason: UInt8, attempt: Int) -> Bool {
        reason == busyReason && attempt < busyRetryLimit
    }
    /// The pause before the one RESUME after a drop, so a network that is changing can settle.
    var resumeDelay: Duration = .milliseconds(400)
    /// The pause before each further fresh start while the control connection is up and starts
    /// keep failing; the last one repeats. A terminal that stays busy (REJECT 0x02) costs
    /// `busyRetryLimit + 1` tickets on the first start and one on each later one.
    static let retryDelays: [Duration] = [.seconds(3), .seconds(6), .seconds(12), .seconds(24), .seconds(30)]
    static func retryDelay(afterFailures n: Int) -> Duration { retryDelays[min(max(n, 1), retryDelays.count) - 1] }
    /// Right after the control connection is back, a ticket is refused (`conflict`) until the
    /// app's resync has attached the session again. That is moments away, so those starts are
    /// tried again after `attachRetryDelay`, up to `attachRetryLimit` times, before the backoff.
    static let attachRetryDelay: Duration = .milliseconds(250)
    static let attachRetryLimit = 8
    /// The longest a refused start waits for its session's attach before it goes back to asking
    /// every `attachRetryDelay` (`awaitAttach`): what those retries took together.
    public static let attachWaitCap: Duration = .seconds(2)
    private var attachRetries = 0
    /// Every wait goes through here, so tests can see the waits and skip them.
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) } {
        didSet { fence.sleep = sleep }
    }

    /// Holds input while the screen may be behind the program (`CatchUpFence`).
    let fence = CatchUpFence()
    /// The sink keeps its screen still while the stream catches up (`streamFence`). For what is drawn. What
    /// types, or acts on the screen, asks `isCurrent`.
    public var isFenced: Bool { fence.isShown }
    /// What the person sees is what the program shows, as far as anyone can know: the stream runs, its fence
    /// is down and the control connection is there. A stream that never started has nothing that could be
    /// behind. Of a pane that was never on screen nobody sees anything.
    public var isCurrent: Bool { wasShown && !fence.isUp && !isOver && (link.isConnected || !live) }
    /// Moves each time the fence goes up, so whoever watched the screen for a while can tell that
    /// it was current all along.
    public var fenceCount: Int { fence.epoch }
    /// Tells the user that the fence dropped input (`.paneChanged`, or `.stillReconnecting` when
    /// the stream was not back in time or the pane had no screen yet): nothing failed, so the app
    /// shows it in its neutral style. Without one, `onActionFailed` gets it.
    public var onFenceNotice: (@MainActor (Notice) -> Void)?
    /// Typed text was thrown away or may not have arrived, for whatever reason: the fence, a
    /// dropped queue, a write that failed, a stream that is stopped or parked. Whoever mirrors the
    /// program's line (the keyboard's shadow document) can't count on what it sent so far.
    public var onInputDropped: (@MainActor () -> Void)?
    /// True once the sink has a screen: a snapshot it has restored, or a text it has parsed.
    private var hasScreen = false

    /// `echoGate` is the server's predicted-echo gate: the stream gives it a sample per answered
    /// write of typed text (two clock reads, no traffic). `syncCalls` is the server's gate for
    /// the reads of a sync on a costly path: a write timed while one is out is no sample, and
    /// the stream's own `inputMode` read goes through it ahead of them.
    public convenience init(control: RexControl, sessionID: String, blockID: String, creator: String = "",
                            echoGate: EchoGate? = nil, syncCalls: CallGate? = nil) {
        self.init(control: control, link: control, sessionID: sessionID, blockID: blockID, creator: creator,
                  echoGate: echoGate, syncCalls: syncCalls)
    }

    /// `link` stands in for `control` in tests.
    init(control: RexControl, link: any StreamLink, sessionID: String, blockID: String, creator: String = "",
         echoGate: EchoGate? = nil, syncCalls: CallGate? = nil) {
        self.control = control
        self.link = link
        self.sessionID = sessionID
        self.blockID = blockID
        self.creator = creator
        self.echoGate = echoGate
        self.syncCalls = syncCalls
        link.observeConnected { [weak self] in
            guard let self else { return false }
            self.controlConnected()
            return true
        }
        control.observeVerdict { [weak self] in
            guard let self else { return false }
            self.controlAnswered()
            return true
        }
        control.observeRoute { [weak self] in
            guard let self else { return false }
            self.shortest = nil
            self.routes += 1
            return true
        }
        wireFence()
    }

    // MARK: Predicted echo (docs/terminal.md, Predicted echo)

    /// The server's write round trip and when predictions are on. Nil: no samples.
    public let echoGate: EchoGate?
    /// The server's gate for sync reads on a costly path (cellular, a hotspot). Nil: none.
    private let syncCalls: CallGate?
    /// The clock of every echo time the stream takes; a test passes its own.
    var echoNow: @MainActor () -> Double = { EchoClock.now }
    /// Hears every input call, classified from its bytes, before it is queued. Nil while the
    /// pane's level is `.off`: the key path is then exactly what it is without predictions, one
    /// nil check for each input call, with no number given and no clock read.
    public weak var inputObserver: EchoInputObserver? {
        didSet { if oldValue == nil, inputObserver != nil { echoAttached() } }
    }
    /// Hears what happens to queued input. Nil while the pane's level is `.off`.
    public weak var writeObserver: EchoWriteObserver?
    /// The sequence number of the last input call an observer heard of. Input is numbered only
    /// while `inputObserver` is set.
    public private(set) var inputSeq = 0
    /// The newest input the server answered, as far as an observer heard.
    public private(set) var answeredSeq = 0
    /// When the last answer an observer heard of arrived, or when the observer was set.
    public private(set) var lastAnswerAt: Double?
    /// The number that stands for all input queued or out when the observer was set: it had no
    /// number of its own.
    private var unseenThrough = 0
    private var settleSerial = 0

    /// The acknowledgement state a predictor starts from.
    public var echoAck: (lastSeq: Int, answeredThrough: Int, settled: Bool) {
        let settled = lastAnswerAt.map { echoNow() - $0 >= EchoPredictor.settle } ?? true
        return (inputSeq, hasPendingInput ? answeredSeq : inputSeq, settled)
    }

    /// This phone typed in the pane before, here or through an earlier stream. Focus reports don't count.
    public var wasTypedInto: Bool { control.inputActivity.typed(in: blockID) > 0 }

    /// An observer was set. Input still queued or out was never numbered: one number stands for
    /// all of it, so nothing new counts as acknowledged before it is answered. Answers that
    /// came unobserved left no time, so the stream counts as settled only 50 ms from now.
    private func echoAttached() {
        if wasTypedInto, inFlight || queueHoldsInput {
            inputSeq += 1
            unseenThrough = inputSeq
        } else {
            answeredSeq = inputSeq
        }
        let at = echoNow()
        lastAnswerAt = at
        settleAfter(at)
    }

    /// The number of the last input call `item` holds, as the observer knows it.
    private func seq(_ item: InputItem) -> Int { max(item.through, unseenThrough) }

    /// The number the answer to `item` acknowledges, a refusal too. The number that stands for unseen input
    /// is acknowledged only by the answer that covers all of it: an item that also holds
    /// numbered input (it left after everything unseen), or the last input of the queue. An
    /// earlier unseen item's answer acknowledges nothing new, so no guess starts on a screen
    /// that still lacks the echo of input on its way.
    private func acknowledged(by item: InputItem) -> Int {
        if item.through >= unseenThrough || !queueHoldsInput { return seq(item) }
        return unseenThrough - 1
    }

    /// Counts an input call, numbers it and tells the observer what it is. Without an observer it
    /// only counts: the item carries the last number given, and `echoAttached` covers it.
    /// `typing` false: the terminal said it by itself (`isFocusReport`), so it gets no number of its own.
    @inline(__always)
    private func noteInput(_ kind: @autoclosure () -> EchoInputKind, typing: Bool = true) -> Int {
        if typing { control.inputActivity.noteTyped(in: blockID) }
        guard let observer = inputObserver else { return inputSeq }
        if typing { inputSeq += 1 }
        observer.input(kind(), seq: inputSeq)
        return inputSeq
    }

    /// The server answered the item holding input through `seq`. Its settle op follows 50 ms
    /// later unless a newer answer replaces it.
    private func echoAnswered(through seq: Int, at: Double) {
        guard let observer = writeObserver else { return }
        answeredSeq = max(answeredSeq, seq)
        lastAnswerAt = at
        observer.answered(through: seq, at: at)
        settleAfter(at)
    }

    private func settleAfter(_ at: Double) {
        settleSerial += 1
        let serial = settleSerial, sleep = self.sleep
        Task { [weak self] in
            await sleep(.milliseconds(50))
            guard let self, self.settleSerial == serial else { return }
            self.writeObserver?.settled(after: at)
        }
    }

    private func echoCleared(_ reason: EchoClearReason, through seq: Int? = nil) {
        writeObserver?.cleared(reason, through: seq ?? inputSeq)
    }

    /// The terminal's (echo, canonical) state, for a pane that must prove its program echoes
    /// what is typed. Nil when nothing was read or the read failed or lacks a field.
    ///
    /// It reads `terminal.input_mode` only when nothing nearer answers:
    /// - never while the server's gate is off, or without one: nothing predicts then;
    /// - never for another creator's pane, which has no such method;
    /// - never when `marked`: the shell sends OSC 133, and its marks say where input is read;
    /// - otherwise one read, outside the input queue (its order against writes does not
    ///   matter). On a slow link it goes through the sync's gate as a call for the user: at
    ///   once, ahead of every sync read, which yield a place to it.
    public func inputMode(marked: Bool) async -> EchoInputMode? {
        guard let gate = echoGate, gate.effective != .off, !marked, BlockCall.isShell(creator: creator) else { return nil }
        let reply: JSONObject?
        if control.linkIsSlow, let syncCalls {
            reply = await syncCalls.run(priority: .user) { try? await self.blockCall("com.superlogical.terminal.input_mode") }
        } else {
            reply = try? await blockCall("com.superlogical.terminal.input_mode")
        }
        return EchoInputMode(reply: reply)
    }

    /// The fence's ties to the stream.
    private func wireFence() {
        fence.onShow = { [weak self] in
            guard let self else { return }
            // A focus report made before it may be for another program by then: the sink says anew where
            // the pane is as the fence comes down, to one that asks.
            self.inputQueue.removeAll(where: \.isFocusReport)
            self.inputChanged()
            self.sink?.streamFence(true, screen: self.hasScreen)
            self.armWait()
        }
        fence.onMoved = { [weak self] in
            guard let self, self.snapshotState == .none, !self.resyncing, self.decoding == nil, !self.keptFrame,
                  self.sink?.streamShowsScreenItHeld() != true else { return }
            self.fence.leftScreen()
            if self.inputWaits { self.dropWaiting(.paneChanged) }
        }
        fence.onLowering = { [weak self] in self?.judgeWaiting() }
        fence.onDown = { [weak self] shown in
            guard let self else { return }
            self.inputChanged()
            if shown { self.sink?.streamFence(false, screen: self.hasScreen) }
            // What waited in the queue goes now, then whoever waited for the screen.
            self.pump()
            self.runWaiters()
        }
        fence.present = { [weak self] done in
            guard let sink = self?.sink else { return done() }
            sink.streamPresents(done)
        }
        fence.drained = { [weak self] done in
            guard let sink = self?.sink else { return done() }
            sink.streamWhenParsed(done)
        }
    }

    /// The screen may be behind from now on. `quietly`: nobody needs to know before something is typed.
    private func raiseFence(quietly: Bool = false) {
        closed = false
        revokeInterrupts()
        if inputQueue.contains(where: \.isReport) {
            inputQueue.removeAll(where: \.isReport)
            echoCleared(.fence)
        }
        if !fence.isUp { sizeMoved = false }
        // Text that is out may come back, if the link never took it: this is the screen it was typed at.
        fence.raise(exact: hasScreen, quietly: quietly && !queueHoldsInput && !(inFlight && textIsOut))
        inputChanged()
        armWait()
    }

    /// The stream is over, closed or parked: the fence is gone, and whatever waited for it.
    private func endFence() {
        waiters = []
        fence.reset()
    }

    /// Nothing typed was sent, and nothing failed.
    private func say(_ notice: Notice) {
        if let onFenceNotice { onFenceNotice(notice) } else { onActionFailed?(notice) }
    }

    /// The host asked the server for a new size for this pane (true), or that ended: the pane
    /// was resized, the claim was given up, or another client took it. While one is on its way
    /// a raised fence stays up: the resize changes the screen.
    public func setClaimPending(_ pending: Bool) {
        if fence.claimPending, !pending { claimEnded = now() }
        fence.setClaimPending(pending)
    }
    public var isClaimPending: Bool { fence.claimPending }

    /// The host's resize was answered while the fence is up: the program may redraw for it, and
    /// the fence waits for that (`CatchUpFence.expectRedraw`), until the stream shows that no size changed.
    public func resizedBehindFence() {
        claimEnded = now()
        fence.expectRedraw()
        // The ping of a first showing may have left before this answer: it says nothing of what came with the new size.
        if fence.isFirstShowing { arriveIfCurrent() } else { askAfterResize() }
    }

    /// The pane's size changed since the fence went up, or may have where this stream can't show it: a fresh one
    /// begins with the new size in its snapshot.
    private var sizeMoved = false

    /// A program redraws only for another size, and a stream that goes on says every change of it, in order and
    /// before the resize's answer. So with a pong to a ping from after that answer, and no change, no redraw comes.
    /// A ping of its own: nothing waits for it that did not wait before.
    private func askAfterResize() {
        guard owesNothing, fence.awaitsRedraw, !sizeMoved, let socket = ws else { return }
        let mine = fence.epoch
        Task { [weak self] in
            guard (try? await socket.pingBehindMessages()) != nil, let self, self.ws === socket, self.fence.epoch == mine,
                  !self.sizeMoved else { return }
            self.fence.expectsNoRedraw()
        }
    }

    /// The sink's screen follows the stream again before the fence is down.
    public func screenFollows() { fence.follows() }

    /// Something the person began, a paste that is asked about, is meant for the screen of this moment.
    /// If that may be behind, it keeps still from here on, as for a typed key.
    public func holdScreen() { if fence.isUp { fence.show(exact: hasScreen) } }

    /// The fence waits for the program's redraw for our resize: the screen stays still until it
    /// comes down.
    public var awaitsRedraw: Bool { fence.awaitsRedraw }

    /// Runs `body` once the screen is current (`isCurrent`), now or later. Never, if the stream stops or
    /// parks first. Waiting raises nothing.
    public func whenCurrent(_ body: @escaping @MainActor () -> Void) {
        waiters.append(body)
        runWaiters()
    }

    private var waiters: [@MainActor () -> Void] = []

    private func runWaiters() {
        // Asked for each: the one before it may have changed that.
        while isCurrent, !waiters.isEmpty { waiters.removeFirst()() }
    }

    /// The caller dropped something that acts on the screen as it is now (a typed path, a key's action),
    /// because that isn't current. What was typed before it ends with it, since what follows would mean
    /// something else. The user is told, once per fence.
    public func noteFenceDrop() {
        if live, !fence.isUp { raiseFence(quietly: true) }
        if fence.isUp { dropWaiting() } else { say(.stillReconnecting) }
    }

    /// The sink shows a picture of a newer screen over its own while the stream catches up. What
    /// waits is dropped, and nothing is taken or sent until the fence is down.
    public func screenCovered() {
        revokeInterrupts()
        if fence.isUp, inputWaits { dropWaiting() }
        fence.screenCovered()
    }

    public func start() {
        // Also one that was stopped before anybody had seen it.
        wasShown = true
        begin()
    }

    private func begin() {
        stopped = false
        isParked = false
        failedStarts = 0
        attachRetries = 0
        control.streamStarted(self)
        owesFirstScreen = true
        isOpening = true
        raiseFence()
        Task { await self.fullStart() }
    }

    /// Ends the stream for a pane that is closed or off screen. Input still queued is dropped:
    /// keys typed for a pane must not go out when it is opened again later.
    public func stop() {
        stopped = true
        isParked = false
        isMoving = false
        dropWhileMoving = nil
        closeHeld = false
        gen += 1
        endAttachWait()
        live = false
        waitingForControl = false
        token = nil
        snapshotSerial += 1
        failedStarts = 0
        attachRetries = 0
        dropInput()
        endFence()
        hasScreen = false
        decoding = nil
        keptFrame = false
        // A write still out ends on its own; a read waiting for this pane's input waits no more.
        hasPendingInput = false
        control.inputActivity.remove(ObjectIdentifier(self))
        control.streamStopped(self)
        endSnapshotTurn()
        leaveHandshake()
        ws?.close()
        ws = nil
        wakeReader()
    }

    /// Sets the stream aside for a pane that left the screen and may be back: no socket, no
    /// timer, no work until `unpark()`. Unlike `stop()` it keeps what a RESUME needs (the token,
    /// the byte count, the filter's place in the stream), and it drops the data socket without a
    /// status 1000 close, so the server keeps the stream for its resume window.
    ///
    /// Input still queued is dropped, as on `stop()`: keys typed for a pane must not go out when
    /// it is shown again later. A request that is out ends on its own and is never sent again.
    ///
    /// A snapshot that is cut here on a slow link is not resumed: what is on its way counts as sent for the
    /// server, so it would refuse the count, after a connection and a round trip.
    public func park() {
        guard !stopped else { return }
        if snapshotState != .none, control.linkIsMeasuredSlow { token = nil }
        stopped = true
        isParked = true
        cutRead()
        endCloseHold()
        gen += 1
        endAttachWait()
        waitingForControl = false
        failedStarts = 0
        attachRetries = 0
        // What was typed is lost here, and the user has moved on. A message that had begun to leave
        // says itself what became of it.
        if inputQueue.contains(where: \.isText), !queueHoldsBegunMessage { say(.stillReconnecting) }
        dropInput()
        endFence()
        keptFrame = false
        hasPendingInput = false
        control.inputActivity.remove(ObjectIdentifier(self))
        control.streamStopped(self)
        // The resume window runs from the moment the socket goes; an earlier drop keeps its time.
        if live || droppedAt == nil { droppedAt = now() }
        live = false
        endSnapshotTurn()
        leaveHandshake()
        ws?.abort()
        ws = nil
        wakeReader()
    }

    /// The parked pane is on screen again. The fence goes up at once. If the server can still
    /// have the stream, one RESUME follows with no ticket, once the control connection lets it,
    /// and only the missed bytes arrive; otherwise, or if it is refused, a fresh start, which
    /// leaves the sink's screen as it is until the new snapshot begins.
    public func unpark() {
        guard isParked else { return }
        isParked = false
        stopped = false
        control.streamStarted(self)
        isOpening = true
        raiseFence()
        let myGen = gen
        Task {
            guard myGen == self.gen, !self.stopped else { return }
            await self.resumeOrStart(gen: myGen)
        }
    }

    /// A pane whose stream kept running while it was off screen is on screen again. The screen
    /// it shows is the stream's, but its size may be about to change (a fit claim that lapsed is
    /// claimed again), so the fence goes up as for any return, and comes down as soon as the
    /// stream is quiet and no claim is on its way. A stream that is not live has it up already,
    /// and so has one whose snapshot is still arriving: those come down by their own arrival.
    public func returned() {
        guard !stopped, live, !fence.isShown, snapshotState == .none else { return }
        // Its stream ran on, so nothing is owed and nothing is asked. A check that is open goes on.
        let owes = !owesNothing || check != nil || fence.isUp && !fence.hasArrived
        raiseFence()
        if !owes { fence.arrived() }
    }

    /// A pane whose stream ran on while it was off screen is on screen again, whether its size changes or
    /// not (`returned`, which comes after this). A socket that said nothing for `restLimit` may have died
    /// unseen: it is asked behind a quiet fence, which costs a key typed at once one round trip.
    public func returnedWarm() {
        guard !stopped, owesNothing, maySilenceWatch, link.isConnected, !control.awaitsVerdict else { return }
        if let open = check {
            guard open.after == .silence else { return }
            // What was asked after typed text is asked anew for this return.
            if open.isFenced { return ping() }
        } else {
            guard now() - lastByte >= Self.restLimit else { return }
            raiseFence(quietly: true)
            askSilent(fenced: true)
        }
        fenceSilent()
        runSilenceWatch()
    }

    /// Others give it its part of the link, and wait longer for their own bytes: not for a pane off screen that brings
    /// nothing.
    var isWaitedFor: Bool { live && (isOnScreen || isLoading || now() - lastByte < Self.restLimit) }

    /// Its snapshot is on its way.
    var isLoading: Bool { live && snapshotState != .none }

    /// The stream is live, with no snapshot and no screen read out.
    private var owesNothing: Bool { live && snapshotState == .none && !resyncing }

    /// A WELCOME, a snapshot's end or a screen read's end came. What the server had written by then
    /// may still be on its way, and on a slow link its next message can take far longer than the
    /// fence's quiet. So the socket is asked, and the pong, which comes behind all of that, is the
    /// arrival (`ask`).
    ///
    /// The ping must not leave with the RESUME or the HELLO: the server answers it ahead of the replay,
    /// which it starts to write about 1 ms after its WELCOME.
    private func arriveIfCurrent() {
        guard owesNothing else { return }
        ask(after: .stream)
        askAfterResize()
    }

    /// When this fresh stream's HELLO was handed to its socket. Nil for a RESUME and a second HELLO of one start.
    private var askedForScreen: ContinuousClock.Instant?
    /// When the last claim was answered or given up. One answered before the HELLO left is in the snapshot; after that
    /// the pane may have changed its size behind it.
    private var claimEnded: ContinuousClock.Instant?
    /// The snapshot ended in the message that is being taken apart.
    private var snapshotEnded = false

    /// The snapshot has ended. The server takes it as the HELLO arrives, so it has all the program wrote until then,
    /// and a HELLO is as good a question as a ping: an end that comes as soon as a pong may (`latest`) is the arrival,
    /// with no round trip more. The time counts from the HELLO. A WELCOME and an end that come together say nothing, as
    /// both may have sat in one stall. Without a trip measured on this route, or with anything else open, the socket is asked.
    private func arriveWithSnapshot() {
        guard owesNothing else { return }
        guard let asked = askedForScreen, let trip = control.shortestTrip, now() - asked <= trip + Self.latePong,
              claimEnded.map({ $0 < asked }) ?? true, control.serverRevision >= RexAPI.snapshotAtHello, fence.isUp, !fence.claimPending, check == nil, !inFlight, !keptFrame,
              !control.suspended || control.policy.worksInBackground else { return arriveIfCurrent() }
        // What a first pong would have told of this socket.
        shortest = trip
        endSilenceWatch()
        fence.arrived()
        askAfterResize()
    }

    deinit {
        // A stream that goes without `stop()` takes its input out of the count, so no read
        // waits on it.
        let activity = control.inputActivity, key = ObjectIdentifier(self)
        Task { @MainActor in activity.remove(key) }
    }

    /// Re-read the whole screen and open a fresh stream, also of a pane that was parked. Queued input is
    /// left to the fence, but for a Ctrl-C that was to pass it, which is dropped with all that waits.
    public func restart() {
        if unseenEnds() { return }
        let passing = inputQueue.contains(where: \.passes)
        raiseFence()
        if passing { dropWaiting() }
        if stopped {
            isParked = false
            control.streamStarted(self)
        }
        endCloseHold()
        gen += 1
        endAttachWait()
        live = false
        waitingForControl = false
        // The old stream is over: a status 1000 close ends it on the server.
        token = nil
        snapshotSerial += 1
        endSnapshotTurn()
        leaveHandshake()
        ws?.close()
        ws = nil
        wakeReader()
        stopped = false
        Task { await self.fullStart() }
    }

    // MARK: Moving to another session (docs/terminal.md, A tab that moves)

    /// The pane's tab is about to move to another session (`session.transfer_window`). The
    /// server ends the streams opened through the session it leaves, so from now until
    /// `moved(to:)` or `moveFailed()` a drop of the data socket neither ends the stream nor
    /// resumes it: the fence goes up and the screen stays.
    public func expectMove() {
        guard !stopped else { return }
        isMoving = true
        // A close that waits for this word now waits for the move's end instead.
        closeHeld = false
    }

    /// The pane's tab is in `session` now. Its stream through the old session is over (the
    /// server ended it, or will), so a RESUME could only be refused: a running stream starts
    /// afresh through the new session, and the screen stays until the new snapshot, behind the
    /// fence (`restart()`). A parked stream starts so when it is shown again. Queued input named
    /// the old session and is dropped: input is never sent anywhere but where it was typed.
    public func moved(to session: String) {
        isMoving = false
        dropWhileMoving = nil
        closeHeld = false
        guard session != sessionID else { return }
        sessionID = session
        token = nil
        // The fence goes up first, so what is typed from here on doesn't go without what is lost. Its
        // notice is for what never left; a message that had begun to leave says itself what became of it.
        if !stopped, inFlight && textIsOut || queueHoldsInput {
            raiseFence()
            if queueHoldsInput { dropWaiting() }
        }
        dropInput()
        guard !stopped else { return }
        restart()
    }

    /// The move didn't happen: the stream stays where it was, and a drop that came meanwhile
    /// goes on as any drop does.
    public func moveFailed() {
        guard isMoving else { return }
        isMoving = false
        closeHeld = false
        guard let code = dropWhileMoving else { return }
        dropWhileMoving = nil
        guard !stopped else { return }
        afterDrop(code: code, gen: gen)
    }

    /// How long `wake()` waits for the data socket to answer a ping before it drops it, when
    /// the control connection has no verdict to wait for (the app was not in the background).
    /// Bytes that came meanwhile earn the socket the same time again (`judge`).
    var wakeTimeout: Duration = .milliseconds(2500)
    /// After the background the stream has no deadline of its own: it follows the control
    /// connection's verdict. Once that connection has answered, a data socket that still has
    /// not gets this long, then it is dropped.
    var wakeGrace: Duration = .milliseconds(500)
    /// The end of a check, however alive its socket is. Not of one after typed text: its pong can be behind minutes
    /// of output, and the socket's own bytes keep it.
    private static let checkLife: Duration = .seconds(60)

    /// The one check of the data socket: whether it works, and whether the stream is current. It begins
    /// with a boundary and has its end from then on. The next boundary puts its own question in its place
    /// (`ask`), and only a return begins a new check.
    private struct SocketCheck {
        /// What the socket is asked after.
        enum Boundary {
            /// The app came back to the front, or the control connection's pong is late: the socket has
            /// been out of sight, and silence soon says that it is dead. Else it has just worked.
            case wake
            /// A WELCOME, or the end of a snapshot or a screen read.
            case stream
            /// A control connection that was lost and is back.
            case reconnect
            /// Typed text that nothing came after (`silenceStep`), with the fence down, or the return of a
            /// pane whose socket was silent (`returnedWarm`).
            case silence
        }
        var after: Boundary
        /// When it began, and `received` then.
        let began: ContinuousClock.Instant
        let from: UInt64
        /// After `.silence`: the fence went up for it, the control connection was asked too, and that answered
        /// with nothing in its way.
        var isFenced = false
        var askedControl = false
        var linkIsFree = false
        /// The ping whose pong counts.
        var ping = 0
        /// How often it was asked again since the last boundary.
        var repeats = 0
        /// The wait that judges it. Nil while the control connection's verdict is still to come.
        var wait: Int?
    }
    private var check: SocketCheck?
    /// Counts pings and waits.
    private var checkSerial = 0
    /// The app was in the background, and no control connection has answered since.
    private var returning = false
    /// The shortest time a pong of this socket took on this route: the link's own round trip. A pong with
    /// output in front of it that took so much longer (`latePong`) is old, as the program wrote on
    /// meanwhile. It is asked for again, so often at most; then it counts.
    private var shortest: Duration?
    /// Counts the route's changes: a ping that left before one measures neither route.
    private var routes = 0
    private static let latePong: Duration = .milliseconds(150)
    /// The same before any pong.
    private static let lateFirstPong: Duration = .milliseconds(300)
    private static let pongRepeats = 2
    /// Counts pongs: also one that says nothing of the screen says that its socket lives.
    private var pongs: UInt64 = 0
    /// Ctrl-C passes a fence that has waited this long for its pong while output came.
    static let interruptWait: Duration = .seconds(1)
    /// The app left the front and the host keeps the frame of that moment on show (`leftFront`).
    private var keptFrame = false

    /// The wait of a handshake's deadline. Apart from `sleep`, which tests skip: skipping this
    /// one would end every handshake at once. A test ends it by hand.
    var handshakeSleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// The deadline of the handshake under way. One scheduled wait, ended with the handshake.
    private var handshakeClock: HandshakeClock?

    /// The stream stops, parks or starts again: nothing waits for an answer any more.
    private func leaveHandshake() {
        handshakeClock?.leave()
        handshakeClock = nil
    }

    /// What this stream's last data socket did when, and what it took to get it, since `forgetSockets()`.
    public struct SocketTimes {
        public fileprivate(set) var dialled, opened, hello, welcome, end: ContinuousClock.Instant?
        public fileprivate(set) var sockets = 0, early = false
    }
    private var times = SocketTimes()
    /// The socket they are of.
    private weak var timed: (any StreamSocket)?

    public var socketTimes: SocketTimes {
        var t = times
        t.opened = timed?.opened ?? t.opened
        t.hello = timed?.firstLeft ?? t.hello
        return t
    }
    /// The pane comes on screen: its times begin here.
    public func forgetSockets() { (times, timed) = (SocketTimes(), nil) }

    /// A data socket that is open and has sent no HELLO or RESUME yet, with its deadline.
    @MainActor
    private final class OpenedSocket {
        let socket: any StreamSocket
        let openedAt: ContinuousClock.Instant
        let clock: HandshakeClock
        /// An early socket listens from the start, so that it knows when the server ends it:
        /// its first message, or its failure. After the HELLO that message is the answer.
        var first: Task<Result<Data?, Error>, Never>?
        /// The first message came. Before a HELLO it can only be the socket's end.
        private var answered = false
        private var closed = false
        /// No HELLO can go on it any more.
        var ended: Bool { answered || closed || clock.expired }

        init(_ socket: any StreamSocket, at: ContinuousClock.Instant, clock: HandshakeClock) {
            self.socket = socket
            self.clock = clock
            openedAt = at
        }

        func listen() {
            let socket = self.socket
            first = Task { [weak self] in
                let r: Result<Data?, Error>
                do { r = .success(try await socket.receive()) } catch { r = .failure(error) }
                self?.answered = true
                return r
            }
        }

        func close() {
            guard !closed, !clock.expired else { return }
            closed = true
            clock.leave()
            socket.close()
        }
    }

    /// The socket a fresh start opened beside its ticket request, until its HELLO goes
    /// (`EarlySocket`). One at a time; whatever moves the stream on closes it (`dropEarly`).
    private var early: OpenedSocket?
    /// Counts the early sockets kept through a wait, so that one's age limit does nothing
    /// for a later one.
    private var earlySerial = 0
    /// The time: an early socket's age, how long ago the stream dropped, and the limit of
    /// `sendOnce`. Tests set it.
    var now: @MainActor () -> ContinuousClock.Instant = { .now }
    /// The wait for a kept early socket's age limit. Apart from `sleep`, which tests skip:
    /// skipping this one would close every kept socket at once.
    var earlySleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// Closes the early socket, if there is one: the stream stopped, parked, restarted or
    /// started again, the wait for the attach ended without one, or the app left the front.
    private func dropEarly() {
        // Only when there is one: the wait for the attach sets the socket aside while it ends
        // the wait before (`awaitAttach`), and that must not count as the socket's end, or the
        // age limit it was just kept under (`keepEarly`) would never close it.
        guard let dropped = early else { return }
        earlySerial += 1
        dropped.close()
        early = nil
    }

    /// Opens the early socket of a fresh start, through the same gate as every data socket
    /// (`mayOpen`, `RexControl.openDataSocket`). Nil when it can't be opened: the start goes on
    /// in the order it had without one, and fails where that would.
    private func openEarly() -> OpenedSocket? {
        dropEarly()
        guard mayOpen, let socket = try? dial() else { return nil }
        let opened = opens(socket, fresh: true)
        opened.listen()
        early = opened
        return opened
    }

    /// The class of this stream's sockets while nobody has seen the pane and the link is slow.
    public var aheadClass = SocketClass.background
    /// Hears the class of each socket as it is dialled.
    public var onDial: (@MainActor (SocketClass) -> Void)?

    private func dial() throws -> any StreamSocket {
        let kind = !wasShown && control.linkIsSlow ? aheadClass : .normal
        let socket = try link.openDataSocket(subprotocol: "rex.data.terminal.v1", of: kind)
        onDial?(kind)
        dials += 1
        if kind == .background { speakBeside() }
        return socket
    }
    private var dials = 0

    /// A background socket gives way only while something else left the phone by the same interface in the last 2 s
    /// (xnu, `TCP_BG_SWITCH_TIME`). Without that it takes the whole line, and a key would find the queue it makes. So the
    /// control connection pings while the history comes, until the pane is shown.
    private func speakBeside() {
        let dial = dials, sleep = besideSleep
        Task { [weak self] in
            while true {
                await sleep(Self.besideEvery)
                guard let self, dial == self.dials, !self.wasShown, self.loadsHistory else { return }
                let link = self.link
                Task { _ = await link.paceProbe() }
            }
        }
    }
    static let besideEvery: Duration = .milliseconds(1500)
    /// Apart from `sleep`, which tests skip: this one would never end.
    var besideSleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// A socket as it opens. The one deadline of its handshake starts here, so an early one's covers the wait for
    /// the ticket too: the connect deadline of the path the phone is on (`RexControl.dataHandshakeWait`).
    private func opens(_ socket: any StreamSocket, fresh: Bool) -> OpenedSocket {
        let sockets = times.sockets + 1
        (times, timed) = (SocketTimes(), socket)
        (times.sockets, times.dialled) = (sockets, now())
        return OpenedSocket(socket, at: now(), clock: HandshakeClock(socket, fresh: fresh, within: control.dataHandshakeWait, sleep: handshakeSleep))
    }

    /// Keeps the early socket through the wait for the session's attach, for `limit` at most.
    private func keepEarly(_ opened: OpenedSocket, for limit: Duration) {
        guard early === opened else { return }
        let serial = earlySerial
        let sleep = earlySleep
        Task { [weak self] in
            await sleep(limit)
            guard let self, serial == self.earlySerial, self.early === opened else { return }
            // Too old for a HELLO: the server would end it in a moment.
            self.dropEarly()
        }
    }

    /// The app went to the background (`RexControl.enteredBackground`): a handshake that is
    /// under way is given up now, as its deadline would give it up, so nothing waits or fires
    /// there. A RESUME keeps its token, and the stream waits for the control connection's
    /// verdict after the return; the handshake it makes then has a deadline of its own.
    func enteredBackground() {
        // No socket is judged or asked there, and what it answers there says nothing of the return,
        // which begins a new check: `wake()`, or the control connection's first word (`settleCheck`).
        check = nil
        endSilenceWatch()
        returning = true
        handshakeClock?.expireNow()
        dropEarly()
        endSnapshotTurn()
    }

    /// A RESUME got no answer in time, with the control connection up, or was given up for the
    /// background. The token is kept, and the fence is up since the drop that led here, so
    /// nothing typed goes out. The stream does not ask the host again by itself: the control
    /// connection is asked whether the host is there (`checkLiveness`). No pong drops the host,
    /// and its next welcome resumes this stream (`controlConnected()`). After a pong the stream
    /// tries again after the pause that follows any failed start (3 s, then 6, 12, 24, and 30 s
    /// from there), with a RESUME for as long as the server can still have the stream and a
    /// fresh start after that. One such retry waits at a time (`retrySerial`).
    /// Counts what may start this stream after a RESUME timed out, so the retry that waits its
    /// pause does nothing once something else has started it.
    private var retrySerial = 0

    private func resumeTimedOut(gen myGen: Int) {
        if unseenEnds() { return }
        sink?.streamStatus(.reconnecting)
        waitingForControl = true
        // In the background, or with the control connection down: its verdict or its welcome
        // goes on from here.
        guard mayOpen else { return }
        failedStarts += 1
        control.checkLiveness()
        let epoch = connectEpoch, delay = Self.retryDelay(afterFailures: failedStarts)
        let sleep = self.sleep, link = self.link
        // One retry at a time: whatever else starts this stream meanwhile (the control
        // connection's verdict or welcome, a fresh start) takes this one's place.
        retrySerial += 1
        let serial = retrySerial
        Task { [weak self] in
            guard (try? await link.ping()) != nil else { return }
            guard let self, serial == self.retrySerial else { return }
            await sleep(delay)
            guard serial == self.retrySerial, myGen == self.gen, !self.stopped, self.waitingForControl,
                  epoch == self.connectEpoch, self.mayOpen else { return }
            self.retrySerial += 1
            self.waitingForControl = false
            await self.resumeOrStart(gen: myGen)
        }
    }

    /// Back in the foreground. A data socket that looks open may have died while the app was
    /// suspended, and the screen would stay frozen until it times out. So it is pinged, on the
    /// socket it has: a socket that fails is handled like any drop, and one that doesn't answer
    /// is dropped (`abort`, no status 1000). When that is follows the control connection, which
    /// alone judges a host after the background (`RexControl.awaitsVerdict`): no pong there
    /// drops this socket with it (`hostDied()`), and a pong there gives this one `wakeGrace`
    /// more. Without a verdict to wait for, the socket has `wakeTimeout`. A socket whose bytes
    /// come has longer (`judge`): its pong is behind them. Either way the stream
    /// goes on with a RESUME while the server keeps it, with no new snapshot, once the control
    /// connection lets it (`mayOpen`), else with a fresh start. A socket that answers is live,
    /// and nothing happens.
    public func wake() {
        // What the fence kept was on show until the frame covered it. Nobody saw what came since.
        let hidChange = keptFrame && fence.isShown && fence.hasChanged
        checkSocket()
        keptFrame = false
        guard hidChange else { return }
        fence.leftScreen()
        if inputWaits { dropWaiting(.paneChanged) }
    }

    /// The app leaves the front, or the pane's window does, and the host keeps this frame on show
    /// until the return has caught up, while the stream runs on. What the program writes until the
    /// next `wake()` is on no screen the user sees, whether the fence was up for it or not. That
    /// `wake()` has to come, on screen or off it: the fence goes up here, and waits for it.
    public func leftFront() {
        guard !isOver, live || fence.isUp else { return }
        keptFrame = true
        raiseFence(quietly: true)
    }

    /// Asks the data socket, on that socket, whether it still works.
    private func checkSocket() {
        if !stopped, live { ask(after: .wake) }
    }

    /// Asks the data socket whether the stream is current, at each boundary: a return, a WELCOME, the
    /// end of a snapshot or a screen read, a control connection that is back. Only a ping that left
    /// after the last one counts, and an arrival from before it counts no more.
    private func ask(after boundary: SocketCheck.Boundary) {
        guard ws != nil else { return }
        // Until the socket answers, nobody knows what the program wrote meanwhile.
        raiseFence(quietly: boundary != .wake)
        // In the background nothing is asked: the return does it. The view hears of that one before the
        // control connection does.
        guard boundary == .wake || !control.suspended || control.policy.worksInBackground else { return check = nil }
        // One that waited for the verdict since the return had its time until now.
        let waited = check.map { $0.after == .wake && $0.wait == nil } == true && snapshotState == .none
        // The silence watch looks out for typed text, and this answers for that too.
        if snapshotState == .none { endSilenceWatch() }
        var next = SocketCheck(after: boundary, began: now(), from: received)
        if boundary != .wake, let open = check {
            next = open
            next.after = boundary
            next.repeats = 0
        }
        check = next
        ping()
        // The control connection's verdict decides (`settleCheck()`, `hostDied()`).
        if !control.awaitsVerdict { judge(after: waited ? wakeGrace : patience) }
    }

    /// The longest time of a pong that had nothing in front of it.
    private var latest: Duration { shortest.map { $0 + Self.latePong } ?? Self.lateFirstPong }

    private func ping() {
        guard let socket = ws else { return }
        let before = received, left = now(), route = routes
        checkSerial += 1
        let serial = checkSerial
        check?.ping = serial
        Task { [weak self] in
            let answered = (try? await socket.pingBehindMessages()) != nil
            guard let self, self.ws === socket, let check = self.check else { return }
            guard answered else {
                guard check.ping == serial else { return }
                if !self.fence.isUp { self.raiseFence(quietly: true) }
                return self.dropFailed(socket)
            }
            self.pongs &+= 1
            self.lastByte = self.now()
            let took = self.now() - left, late = self.latest
            // Without output in front of it, or shorter than any other.
            if self.routes == route, self.received == before || took < self.shortest ?? .zero { self.shortest = min(self.shortest ?? took, took) }
            guard check.ping == serial else { return }
            if self.fence.isUp, self.owesNothing, self.received != before, took > late, check.repeats < Self.pongRepeats {
                self.check?.repeats += 1
                return self.ping()
            }
            // It left before the fence went up, and the screen may have changed behind it. Or a write is still out:
            // its answer asks anew (`textEnded`).
            let textIsOut = self.inFlight && self.textIsOut
            if check.after == .silence, self.fence.isUp, !check.isFenced || textIsOut {
                self.check?.isFenced = true
                if !textIsOut { self.ping() }
                return
            }
            self.check = nil
            if check.after == .silence { self.endSilenceWatch() }
            // Under a kept frame it is an earlier return's pong, and may be as old as that: the
            // next `wake()` checks anew.
            guard self.owesNothing, !self.keptFrame else { return }
            self.fence.arrived(still: check.after == .reconnect || check.after == .silence)
        }
    }

    /// The ping of `socket` failed, so the socket did. `receive` hands out what came before that, then fails
    /// too and handles the drop. An `abort` now would throw those messages away, and the RESUME ask for them
    /// again. Nothing renews the time it has for that, and a reader that is paused doesn't stop it.
    private func dropFailed(_ socket: any StreamSocket) {
        let myGen = gen, sleep = self.sleep, grace = wakeGrace
        Task { [weak self] in
            await sleep(grace)
            // In the background nothing is dropped: the return asks again.
            guard let self, !self.control.suspended || self.control.policy.worksInBackground else { return }
            self.drop(socket, gen: myGen)
        }
    }

    /// What grows while the checked socket lives. Where all sockets share one connection, its pong
    /// waits behind everything the computer sends there.
    private var signs: UInt64 { received &+ pongs &+ control.dataHandshakeWait.heard() }

    /// The silence a checked socket may keep. Rex sends output in messages of up to 65,536 bytes, and
    /// nothing shows of a message before it is whole: 8 s at 8 KB/s, and panes that share a slow link can
    /// each have one under way. So a return has its short patience only outside a snapshot.
    private var patience: Duration {
        let deadline = Duration.seconds(control.dataHandshakeWait.seconds())
        // It holds two such messages at 8 KB/s.
        guard check?.after == .wake else { return deadline * 2 * max((control.streamsLive + 1) / 2, 1) }
        return snapshotState == .none ? wakeTimeout : max(wakeTimeout, deadline)
    }

    /// Drops the checked socket once it was silent for a whole wait: `first`, then `patience` each time.
    /// While its bytes come its pong is behind them, until the check's own end (`checkLife`). A newer wait takes
    /// the place of this one.
    private func judge(after first: Duration) {
        guard let open = check else { return }
        let end = open.began + Self.checkLife, isTyped = open.after == .silence
        checkSerial += 1
        check?.wait = checkSerial
        let mine = checkSerial, sleep = self.sleep
        var next = isTyped ? first : min(first, end - now()), seen = (all: signs, own: received)
        Task { [weak self] in
            while true {
                await sleep(next)
                // No pong comes past a message that nobody reads: `resumeReading()` starts over.
                guard let self, self.check?.wait == mine, !self.readingPaused, let socket = self.ws else { return }
                let left = end - self.now()
                guard isTyped && self.received != seen.own || self.signs != seen.all && left > .zero else {
                    return self.drop(socket, gen: self.gen)
                }
                seen = (self.signs, self.received)
                next = isTyped ? self.patience : min(self.patience, left)
            }
        }
    }

    /// The control connection works, so a check that waited for its verdict is judged now, and a return
    /// that nobody checked yet is.
    private func settleCheck() {
        if returning, check == nil, fence.isUp, !fence.hasArrived, !stopped, owesNothing { ask(after: .wake) }
        if returning, live, snapshotState != .none {
            lastByte = now()
            runSilenceWatch()
        }
        returning = false
        guard let check, check.wait == nil else { return }
        judge(after: check.after == .wake && snapshotState == .none ? wakeGrace : patience)
    }

    /// The host's control socket got no answer (`RexControl.hostDied`): this stream's socket is
    /// as dead. It is dropped with no close frame, so the server keeps the stream and the token
    /// stays good; the drop raises the fence and the stream waits for the control connection.
    func hostDied() {
        endSnapshotTurn()
        guard !stopped, let socket = ws else { return }
        check = nil
        socket.abort()
    }

    /// The control connection is lost, however that came, and nothing was tried again yet. A pane nobody has seen has no
    /// part in what follows: its stream ends here, and the server can go on with it later.
    func controlLost() { _ = unseenEnds() }

    /// The control connection's ping passed its deadline and waits on (`RexControl.controlLate`),
    /// because bytes come on some socket of the computer. That says nothing about this one: the
    /// pane takes no input until its own socket has answered. A pane whose snapshot or screen read
    /// is under way takes none as it is, and its pong would be behind all of that. One that is
    /// being checked goes on with that check.
    func controlLate() {
        guard snapshotState == .none, !resyncing, check == nil || check?.after == .silence && !fence.isUp else { return }
        checkSocket()
    }

    // MARK: A socket that says nothing (docs/terminal.md, Reconnect)

    /// The wait of the silence watch. Apart from `sleep`, which tests skip: skipping this one would take
    /// every socket for silent.
    var silenceSleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// Typed text was delivered at this time, and nothing came on this socket since it left.
    private var typedAt: ContinuousClock.Instant?
    /// `received` as the text that left last did.
    private var receivedAtSend: UInt64 = 0
    /// Text longer than this takes its time on a slow link, and so does what the program writes to it.
    private static let shortText = 1024
    /// The one timer behind `silenceStep`. It sleeps on when a byte came and more is typed.
    private var silenceWatch: Task<Void, Never>?
    /// When the last message or WELCOME came on the data socket, or reading went on.
    private var lastByte: ContinuousClock.Instant = .now
    private static let restLimit: Duration = .seconds(10)
    /// What a connection that all sockets share had brought at the last look at a snapshot.
    private var linkHeard: UInt64 = 0
    /// How long after its ping a silent socket is dropped, when the control connection works.
    private static let silenceLimit: Duration = .seconds(10)

    /// How long delivered text, and then the ping, may go without an answer: a program answers a key within
    /// a round trip, or not at all.
    private var silenceWait: Duration { max(.seconds(3), (shortest ?? .zero) * 6) }

    /// Nothing waits or asks in the background, nor while a pong could only come behind a message that nobody reads.
    private var maySilenceWatch: Bool { !readingPaused && (!control.suspended || control.policy.worksInBackground) }

    private func endSilenceWatch() {
        typedAt = nil
        silenceWatch?.cancel()
        silenceWatch = nil
    }

    /// The socket brought something: it lives. A fence that is up still waits for the pong behind what came.
    private func heardSomething() {
        lastByte = now()
        typedAt = nil
        if check?.after == .silence, check?.isFenced == false { check = nil }
    }

    /// Text leaves. Nobody watches while a long one is on its way.
    private func textLeaves(_ text: String) {
        receivedAtSend = received
        guard text.utf8.count > Self.shortText else { return }
        typedAt = nil
        if check?.after == .silence, check?.isFenced == false { check = nil }
    }

    /// A write is answered. A program may have nothing to say to its text, so this only watches.
    private func textEnded(_ text: String, delivered: Bool) {
        // The fence went up while it was out. What it does to the screen comes behind this answer.
        if check?.after == .silence, check?.isFenced == true { return ping() }
        guard delivered, typedAt == nil, live, check == nil, snapshotState == .none, received == receivedAtSend, maySilenceWatch,
              text.utf8.count <= Self.shortText else { return }
        typedAt = now()
        runSilenceWatch()
    }

    /// The control connection got no answer to typed text for a while, and has asked whether the host is there. After
    /// a gap each connection recovers in its own time, and a pong here, which is no verdict on this socket, gives
    /// that one the time for its own (`PongWait`). Over SSH they are one connection.
    func showLife() {
        guard live, inFlight, textIsOut, !readingPaused, control.dataHandshakeWait.heard() == 0, let socket = ws else { return }
        Task { try? await socket.ping() }
    }

    private func runSilenceWatch() {
        guard silenceWatch == nil, maySilenceWatch else { return }
        let sleep = silenceSleep
        silenceWatch = Task { [weak self] in
            while !Task.isCancelled, let wait = self?.silenceStep() { await sleep(wait) }
            if !Task.isCancelled { self?.silenceWatch = nil }
        }
    }

    /// What the silence has come to, and how long until the next look; nil when there is nothing to watch.
    ///
    /// Delivered text that nothing came after for `silenceWait` costs one ping, with no fence: most often the
    /// program has nothing to say. From that ping on the socket has the patience of any check (`judge`). Without a
    /// pong for `silenceWait` the fence goes up quietly, with a ping of its own, and the control connection is
    /// asked, once. Only where that proves that nothing else is on the line is the socket dropped sooner
    /// (`dropSilent`).
    private func silenceStep() -> Duration? {
        if snapshotState != .none { return snapshotStep() }
        guard maySilenceWatch else { return nil }
        if let typed = typedAt {
            let left = typed + silenceWait - now()
            guard left <= .zero else { return left }
            askSilent()
        }
        guard let open = check, open.after == .silence else { return nil }
        if !open.askedControl {
            let left = open.began + silenceWait - now()
            guard left <= .zero else { return left }
            fenceSilent()
            check?.askedControl = true
            askControl()
        }
        let left = open.began + Self.silenceLimit - now()
        guard left <= .zero else { return left }
        dropSilent()
        return nil
    }

    /// The same for a snapshot on its way. Nothing is asked: a pong would come behind the message under
    /// way, and says no more than that message does. So the socket is dropped once nothing came for three
    /// connect deadlines, and as often that as streams of this connection load: each may have a message of 64 KB
    /// under way, and they share the line.
    private func snapshotStep() -> Duration? {
        guard live, maySilenceWatch, let socket = ws else { return nil }
        let heard = control.dataHandshakeWait.heard()
        if heard != linkHeard {
            linkHeard = heard
            lastByte = now()
        }
        let left = lastByte + .seconds(control.dataHandshakeWait.seconds()) * 3 * max(control.streamsLoading, 1) - now()
        guard left <= .zero else { return left }
        drop(socket, gen: gen)
        return nil
    }

    /// Pings the data socket, and leaves the fence as it is. `fenced`: that went up for it, just now.
    private func askSilent(fenced: Bool = false) {
        typedAt = nil
        check = SocketCheck(after: .silence, began: now(), from: received, isFenced: fenced)
        ping()
        judge(after: patience)
    }

    /// The fence goes up for a silent socket, with a ping of its own: an older one's pong says nothing of what the
    /// program wrote since.
    private func fenceSilent() {
        guard check?.isFenced == false else { return }
        check?.isFenced = true
        raiseFence(quietly: true)
        ping()
    }

    /// Asks the control connection, behind the data socket's unanswered ping, whether the link is free: it
    /// answers as fast as the link can, and nothing large is on its way. A later answer is none: the link was
    /// away, and each connection recovers in its own time.
    private func askControl() {
        guard control.carriesOnly(self), let asked = check?.ping else { return }
        let link = self.link, left = now()
        Task { [weak self] in
            guard await link.paceProbe() == .answered, let self, self.check?.ping == asked,
                  self.now() - left <= self.latest else { return }
            self.check?.linkIsFree = true
        }
    }

    /// Drops the silent socket before its patience ends, if nothing but its end explains the silence.
    private func dropSilent() {
        guard let open = check, open.linkIsFree, open.from == received, owesNothing, control.carriesOnly(self),
              let socket = ws else { return }
        drop(socket, gen: gen)
    }

    /// Ends a socket that stopped answering, if it is still this stream's: its `receive` fails,
    /// and `handleDataDrop` takes it from there.
    private func drop(_ socket: any StreamSocket, gen myGen: Int) {
        guard myGen == gen, !stopped, ws === socket else { return }
        check = nil
        socket.abort()
    }

    /// Stops reading the data socket: the message being waited for, if any, is still taken and
    /// passed on, and no further one is asked for until `resumeReading()`. For a sink that has
    /// more output than it can hold (see "Backpressure" above). The state outlives reconnects,
    /// `stop()` and `restart()`: only `resumeReading()` ends it. The byte count a RESUME sends
    /// is not affected: it counts what was taken.
    public func pauseReading() { readingPaused = true }

    /// Goes on reading where `pauseReading()` stopped.
    public func resumeReading() {
        // Its pong could not come while a message was unread.
        if readingPaused, let open = check {
            if open.after == .silence, !open.isFenced {
                check = nil
                typedAt = now()
            } else if open.wait != nil {
                check?.linkIsFree = false
                judge(after: patience)
            }
        }
        if typedAt != nil { typedAt = now() }
        lastByte = now()
        readingPaused = false
        if typedAt != nil || live && snapshotState != .none { runSilenceWatch() }
        wakeReader()
    }

    /// Lets a paused receive loop look again: reading was resumed, or its stream is over (`gen`).
    private func wakeReader() {
        readWaiter?.resume()
        readWaiter = nil
    }

    /// Returns once reading is allowed, or at once when `myGen` is no longer the stream's.
    private func waitToRead(gen myGen: Int) async {
        while readingPaused, myGen == gen {
            await withCheckedContinuation { readWaiter = $0 }
        }
    }

    /// The control connection is connected (again).
    private func controlConnected() {
        connectEpoch += 1
        retrySerial += 1
        attachRetries = 0
        echoCleared(.reconnected)
        if !clientSurvives {
            // A new client's welcome says that the server has ended this stream, whatever the
            // socket answered before. What was typed for it ends with it.
            if live, let socket = ws {
                raiseFence()
                drop(socket, gen: gen)
            }
            // The fresh stream is what the return gets.
            if !control.suspended { returning = false }
            revokeInterrupts()
            if fence.isUp, inputWaits { dropWaiting() }
        } else {
            // What cut it may have cut or stalled the data socket too, and the stream hears of that only
            // once it has read all that came before. So nothing leaves until this socket has answered.
            // The connection that owed a verdict on the return is gone, and this one is the verdict.
            if !stopped, owesNothing { ask(after: returning && !control.suspended ? .wake : .reconnect) }
            settleCheck()
        }
        if waitingForControl, !stopped {
            waitingForControl = false
            let myGen = gen
            Task {
                guard myGen == self.gen, !self.stopped else { return }
                await self.resumeOrStart(gen: myGen)
            }
        }
        pump()
    }

    /// Back in the foreground, the control connection that was up answered its ping: a stream
    /// that waited for that verdict goes on. Not a reconnect: no call was lost and nothing is
    /// owed a new start.
    private func controlAnswered() {
        // The host is there. A data socket that was pinged at the return and still has not
        // answered gets a moment more, then it is taken for dead, unless its bytes come.
        settleCheck()
        guard waitingForControl, !stopped, mayOpen else { return }
        retrySerial += 1
        waitingForControl = false
        let myGen = gen
        Task {
            guard myGen == self.gen, !self.stopped else { return }
            await self.resumeOrStart(gen: myGen)
        }
    }

    /// The host's one gate, on the data side: a socket may be opened to it only while its
    /// control connection has its welcome, and not in the background or, after it, before that
    /// connection has answered (`RexControl.holdsData`).
    private var mayOpen: Bool { link.isConnected && !control.holdsData }

    /// Nothing can be done until the control connection is back, or has answered after the
    /// background; `controlConnected()` or `controlAnswered()` goes on.
    private func waitForControl() {
        if unseenEnds() { return }
        waitingForControl = true
        sink?.streamStatus(.reconnecting)
    }

    /// Whether the server can still have the dropped stream: there was a WELCOME, no refusal
    /// since, and the time it keeps a stream for hasn't passed.
    private var canResume: Bool {
        guard token != nil, let droppedAt else { return false }
        return now() - droppedAt < resumeWindow
    }

    /// The control connection's client count when this stream was last welcomed
    /// (`StreamLink.clientGeneration`).
    private var welcomedGeneration: Int?

    /// Whether the stream's own client is still on the server. A welcome that started a new
    /// client says the old one has left, and the server stops a client's streams when it
    /// leaves: a RESUME would be refused, with certainty (`ClientContinuity`).
    private var clientSurvives: Bool {
        ClientContinuity.streamSurvives(welcomedUnder: welcomedGeneration, now: link.clientGeneration)
    }

    /// Whether the next start is a RESUME: the server can still have the stream, and the
    /// client that opened it is still there. A RESUME that is certain to be refused is left
    /// out and said in the connection log; the fresh start it would have ended in follows at once.
    private var resumes: Bool {
        guard canResume else { return false }
        if clientSurvives { return true }
        link.note(.resumeSkipped)
        return false
    }

    /// The one start a stream makes when it may go on: a RESUME where it can succeed, a fresh
    /// start otherwise.
    private func resumeOrStart(gen myGen: Int) async {
        if resumes { await resume(gen: myGen) } else { await fullStart() }
    }

    /// Re-read the screen (and scrollback) and redraw it, keeping the data stream open.
    /// Stream output that arrives while the read is in flight is dropped, on the assumption that
    /// the read holds it. That is not exact, because the read and the stream aren't tied together:
    /// output the program writes after the server has formatted the screen, and that arrives
    /// before the read's last call returns, is dropped and lost; output from before the format
    /// whose frames arrive after the read is drawn a second time.
    ///
    /// That is the path of a stream whose snapshot failed. Otherwise it opens a fresh data
    /// stream instead (`restart()`), whose snapshot redraws everything. That costs a ticket and a WebSocket handshake where the read
    /// costs two or three calls on the open control connection (about 5 to 16 ms against 2 ms on
    /// the same host), but it is the one that is exact: the snapshot holds all history, both
    /// screens, every mode and unfinished input, and sits at a known place in the stream. A read
    /// taken beside a running stream can drop or repeat output around it, and is cut to
    /// `snapshotLimit`. The old stream is closed first: the server refuses a second connection to
    /// the same terminal (REJECT 0x02), and a close with status 1000 ends the old stream.
    ///
    /// It does nothing while the stream isn't live. A start that is under way, or owed once the
    /// connection is back, draws everything anyway, and a second one would only cost a ticket.
    public func resync() {
        guard !stopped, ws != nil else { return }
        if !usesGhosttySnapshot { readScreenAndRedraw() } else if live { restart() }
    }

    /// The sink could not restore a Ghostty snapshot it had accepted. Redraws from
    /// `terminal.format` on the open data stream (no reconnect), and stops using snapshots.
    ///
    /// `serial` is the `snapshotSerial` the snapshot ended under: a failure from before a
    /// restart says nothing about the new stream's snapshot, and is ignored. The sink reports it
    /// before it answers a `streamWhenParsed` asked after the snapshot.
    public func snapshotRestoreFailed(of serial: Int) {
        guard serial == snapshotSerial, !ghosttySnapshotFailed else { return }
        ghosttySnapshotFailed = true
        switch snapshotState {
        case .none:
            // No stream to read beside: the next RESUME reads first (`acceptWelcome`).
            guard live else {
                owesScreenRead = true
                return
            }
            // The snapshot's end was no arrival after all: the read's is.
            raiseFence()
            readScreenAndRedraw()
        case .awaiting, .restoring:
            // The snapshot is still on its way. It gets no more parts, and its framing is no
            // longer trusted: the filter scans for the first Rex message, where the read starts.
            // (Called from inside a part, the filter is told by that part's false result.)
            snapshotState = .refused
            endSnapshotTurn()
            if !consuming { filter?.abandonSnapshot() }
        case .refused:
            break
        }
    }

    /// Passes one part of the stream's snapshot to the sink. False once the snapshot can't be
    /// restored: the filter then stops walking its records.
    private func handleSnapshot(_ part: GhosttySnapshotPart, sink: TerminalSink?) -> Bool {
        var offer = snapshotState == .restoring
        if snapshotState == .awaiting, case .begin = part { offer = true }
        var ok = false
        if offer, !ghosttySnapshotFailed {
            // The sink may also report a failure from inside the call.
            ok = sink?.streamGhosttySnapshot(part) == true && !ghosttySnapshotFailed
        }
        if case .end(let complete) = part {
            // The snapshot is over, whole or not: the next pane's may start.
            endSnapshotTurn()
            if ok, complete {
                snapshotState = .none
                let serial = snapshotSerial
                screenGiven { $0.snapshotSerial == serial && !$0.ghosttySnapshotFailed }
                snapshotEnded = true
                times.end = now()
                return true
            }
        } else if ok {
            if case .ready = part { owesFirstScreen = false }
            snapshotState = .restoring
            return true
        }
        // Draw the screen the old way, on this same stream, from the first Rex message on.
        ghosttySnapshotFailed = true
        snapshotState = .refused
        endSnapshotTurn()
        return false
    }

    /// The sink was given a whole screen, a snapshot or a text. It may still be decoding or parsing
    /// it: the pane has a screen only once that is done and `worked`.
    private func screenGiven(worked: @escaping @MainActor (TerminalStream) -> Bool = { _ in true }) {
        owesFirstScreen = false
        screensGiven += 1
        let mine = screensGiven
        decoding = mine
        let parsed: @MainActor () -> Void = { [weak self] in
            guard let self, self.decoding == mine else { return }
            self.decoding = nil
            if worked(self) { self.hasScreen = true }
        }
        if let sink { sink.streamWhenParsed(parsed) } else { parsed() }
    }

    /// How often the data stream has said the pane's size (its `resize` message) since it began.
    private var sizesSaid = 0

    /// The most times one redraw reads the screen, when the pane keeps changing size meanwhile.
    static let screenReads = 3

    /// Reads the screen with `terminal.format` and redraws it. Stream output is dropped until the
    /// read is done; see `resync()` for what that can lose or repeat. A text laid out for a size
    /// the pane no longer has is read again, `screenReads` times at most; then it is drawn as it is.
    private func readScreenAndRedraw() {
        guard !stopped, ws != nil, !unseenEnds() else { return }
        let myGen = gen
        resyncSeq += 1
        let mySeq = resyncSeq
        resyncing = true
        Task {
            defer { if mySeq == self.resyncSeq { self.resyncing = false } }
            do {
                var reads = 0
                var saidBefore: Int, size: JSONObject, screen: String
                repeat {
                    reads += 1
                    // Taken here: the `resize` that asked for this read counts itself after the call.
                    saidBefore = sizesSaid
                    size = try await blockCall("com.superlogical.terminal.size")
                    screen = try await readScreen()
                    // A newer resync or a full restart supersedes this one.
                    guard myGen == gen, mySeq == resyncSeq, !stopped else { return }
                } while reads < Self.screenReads && sizesSaid != saidBefore
                    && (size.int("columns"), size.int("rows")) != (serverCols, serverRows)
                // A resize the stream said while the read was out stands: the read's size may be
                // from before it, and reported now it would read as another client's.
                if sizesSaid == saidBefore {
                    serverCols = max(size.int("columns") ?? serverCols, 2)
                    serverRows = max(size.int("rows") ?? serverRows, 2)
                    owner = size.str("owner")
                    cellPixels = CellPixels(size)
                }
                sizeMoved = true
                fence.changed()
                sink?.streamReset(cols: serverCols, rows: serverRows)
                sink?.streamResized(cols: serverCols, rows: serverRows, owner: owner)
                sink?.streamSnapshot(screen)
                screenGiven()
                // Before the gate, which asks for it. The sink may have asked for a newer read.
                if mySeq == resyncSeq { resyncing = false }
                arriveIfCurrent()
            } catch {
                guard myGen == gen, mySeq == resyncSeq, !stopped else { return }
                restart()
            }
        }
    }

    /// The socket goes while a resync reads the screen. That read counts for nothing any more: the
    /// RESUME would repeat what it holds already.
    private func cutRead() {
        guard resyncing else { return }
        resyncing = false
        resyncSeq += 1
        owesScreenRead = true
    }

    /// - Parameter kept: the early socket of the start that waited for its session's attach,
    ///   still open (`awaitAttach`): this start's ticket goes on it while it is young enough.
    private func fullStart(keeping kept: OpenedSocket? = nil) async {
        // `stop()` may have run between the call that asked for this start and the start itself.
        guard !stopped else {
            kept?.close()
            return
        }
        gen += 1
        retrySerial += 1
        if let kept, early === kept { early = nil }
        endAttachWait()
        var carried = kept
        defer { carried?.close() }
        endSnapshotTurn()
        wakeReader()
        resyncing = false
        // `snapshotState` stays with the old stream's filter until the WELCOME (`beginStream`):
        // a start that never sends its HELLO leaves that stream to a RESUME.
        live = false
        waitingForControl = false
        let myGen = gen
        // The stream's own snapshot replaces step 1; the size comes from the `resize` after it.
        let fromSnapshot = usesGhosttySnapshot
        // Step 1 redraws the sink, so the old stream can't go on after it. With a snapshot the
        // sink is untouched until the HELLO, and the old stream stays resumable until then.
        if !fromSnapshot { token = nil }
        // A fresh start needs a ticket, and so the control connection. It isn't tried without.
        guard mayOpen else { waitForControl(); return }
        owesFirstScreen = true
        if isOpening {
            isOpening = false
            onOpening?()
        }
        // A pane on screen never waits here, nor one that is loaded ahead: who loads it counts them.
        if !isOnScreen, wasShown {
            // It would grow too old in the wait, with nobody to close it.
            if control.snapshotTurns.mustWait { carried?.close(); carried = nil }
            guard await takesTurn(gen: myGen) else { return }
        }
        let epoch = connectEpoch
        sink?.streamStatus(.connecting)
        do {
            if !fromSnapshot {
                // 1. Size and current contents, as escape sequences.
                let size = try await blockCall("com.superlogical.terminal.size")
                serverCols = max(size.int("columns") ?? 80, 2)
                serverRows = max(size.int("rows") ?? 24, 2)
                owner = size.str("owner")
                cellPixels = CellPixels(size)
                let initial = try await readScreen()
                guard myGen == gen, !stopped else { return }
                fence.changed()
                sink?.streamReset(cols: serverCols, rows: serverRows)
                sink?.streamResized(cols: serverCols, rows: serverRows, owner: owner)
                sink?.streamSnapshot(initial)
                screenGiven()
            }

            // 2. Ticket, then the data WebSocket.
            var busyRetries = 0
            while true {
                // The socket opens in the turn the ticket is asked for, and the HELLO goes when
                // both are there (`EarlySocket`). Only the first try: a busy terminal's retries
                // keep their order.
                var opened: OpenedSocket?
                if busyRetries == 0 {
                    if let kept = carried, mayOpen {
                        carried = nil
                        early = kept
                        opened = kept
                    } else {
                        opened = openEarly()
                    }
                }
                let t: JSONObject
                do {
                    t = try await link.call("data.connect", [
                        "session_id": sessionID, "block_id": blockID,
                        "data_ref_id": "terminal", "subprotocol": "rex.data.terminal.v1",
                    ])
                } catch {
                    if let opened, myGen == gen, !stopped, early === opened {
                        let conflict = (error as? RexError)?.code == "conflict"
                        switch EarlySocket.step(ticket: conflict ? .conflict : .failed, ended: opened.ended,
                                                age: now() - opened.openedAt) {
                        case .keep(let limit): keepEarly(opened, for: limit)
                        case .hello, .freshSocket, .close: dropEarly()
                        }
                    }
                    throw error
                }
                guard let ticketStr = t.str("ticket"), let hello = DataFrame.ticketHello(ticketStr) else {
                    if early === opened { dropEarly() }
                    throw RexError.local("bad ticket")
                }
                guard myGen == gen, !stopped else {
                    if early === opened { dropEarly() } else { opened?.close() }
                    return
                }
                // A HELLO ends the stream the server may still keep for a RESUME.
                token = nil
                do {
                    if let opened, early === opened,
                       EarlySocket.step(ticket: .arrived, ended: opened.ended, age: now() - opened.openedAt) == .hello {
                        early = nil
                        earlySerial += 1
                        times.early = true
                        try await handshake(opened, hello: hello, gen: myGen, fresh: true, collectSnapshot: fromSnapshot, isFirst: true)
                    } else {
                        // No early socket, or one that ended or grew too old before the ticket
                        // came: a new socket for this ticket, as a start without one opens it.
                        if early === opened { dropEarly() }
                        try await openData(hello: hello, gen: myGen, fresh: true, collectSnapshot: fromSnapshot, isFirst: busyRetries == 0)
                    }
                    break
                } catch let refused as Refused
                            where wasShown && failedStarts == 0 && Self.retriesHello(reason: refused.reason, attempt: busyRetries) {
                    // The old socket's close hasn't reached the server yet. A refused HELLO used
                    // up its ticket, so each try gets a new one. Past the limit it is a failure,
                    // and the starts that follow a failure ask once each: a terminal that is
                    // still busy seconds later isn't waiting for a close.
                    busyRetries += 1
                    await sleep(.nanoseconds(Int64(Self.busyRetryDelay)))
                    guard myGen == gen, !stopped else { return }
                }
            }
        } catch is HandshakeTimeout {
            // The control connection looked up and the data socket got no answer: it is asked
            // whether the host is there, and this start is a failed one like any other.
            if myGen == gen, !stopped, mayOpen { control.checkLiveness() }
            if myGen == gen { endSnapshotTurn() }
            startFailed(RexError.local("no answer"), gen: myGen, epoch: epoch)
        } catch {
            if myGen == gen { endSnapshotTurn() }
            startFailed(error, gen: myGen, epoch: epoch)
        }
    }

    /// A fresh start failed. Decides who tries next: `RexControl` (the stream waits for it), or,
    /// with the control connection up, the stream itself after a growing pause.
    private func startFailed(_ error: Error, gen myGen: Int, epoch: Int) {
        guard myGen == gen, !stopped else { return }
        if !wasShown {
            dropEarly()
            _ = unseenEnds()
            return
        }
        if link.isConnected, epoch != connectEpoch {
            dropEarly()
            // The control connection came back while this start was failing on the old one.
            // Nothing was waiting for that, so this is the one start it is owed.
            Task {
                guard myGen == self.gen, !self.stopped else { return }
                await self.fullStart()
            }
            return
        }
        guard mayOpen else {
            dropEarly()
            waitForControl()
            return
        }
        let conflict = (error as? RexError)?.code == "conflict"
        // The server's own no to the ticket, for the connection log.
        if let e = error as? RexError, e.status != 0, !e.neverSent {
            link.note(.ticketRefused(conflict: conflict, inARow: conflict ? attachRetries + 1 : failedStarts + 1))
        }
        if conflict, failedStarts == 0, attachRetries < Self.attachRetryLimit {
            attachRetries += 1
            awaitAttach(gen: myGen)
            return
        }
        dropEarly()
        failedStarts += 1
        sink?.streamStatus(.failed(error.localizedDescription))
        let delay = Self.retryDelay(afterFailures: failedStarts)
        let sleep = self.sleep
        Task { [weak self] in
            await sleep(delay)
            guard let self, myGen == self.gen, !self.stopped else { return }
            // Still not connected by now: `fullStart` waits for the control connection.
            await self.fullStart()
        }
    }

    /// The wait for the session's attach that is under way (`StreamLink.whenAttached`).
    private var attachWait: Int?
    /// Counts the waits, so that a wait's cap does nothing for a later one.
    private var attachWaitSerial = 0

    /// A ticket was refused because the pane's session is not attached on this connection yet
    /// (`conflict`, right after a reconnect that started a new client). The app attaches its
    /// sessions again in a moment, so the stream waits for that call's answer and asks for its
    /// ticket at once then, instead of asking again on a timer.
    ///
    /// The wait has a hard cap, `attachWaitCap`. When it passes, and when there is nothing to
    /// wait for (the session is attached, so the refusal has another reason; a server the
    /// connection can't tell that of), the start is tried again after `attachRetryDelay`, as
    /// before. `stop()`, `park()` and `restart()` end the wait, and so do a lost or stopped
    /// control connection and the background (`AttachWaits.cancelAll`): the start that follows
    /// then finds no connection and waits for it, as every start does. It only waits: no
    /// socket is opened and nothing is asked until the ticket.
    private func awaitAttach(gen myGen: Int) {
        // The early socket of the start that was refused stays open through this wait
        // (`EarlySocket`); `endAttachWait` would close it.
        let kept = early
        early = nil
        endAttachWait()
        early = kept
        attachWaitSerial += 1
        let serial = attachWaitSerial
        let sleep = self.sleep
        // Once: the attach, the cap and a cancel may all come.
        let goOn: @MainActor (Bool) -> Void = { [weak self] attached in
            guard let self, serial == self.attachWaitSerial, self.attachWait != nil else { return }
            let id = self.attachWait
            self.attachWait = nil
            if !attached, let id { self.link.cancelAttachWait(id) }
            // Attached: the ticket that follows goes on the early socket, if it is still there.
            // The cap passed or the wait was cancelled: no socket stays open.
            let kept = attached ? self.early : nil
            if !attached { self.dropEarly() }
            guard myGen == self.gen, !self.stopped else {
                self.dropEarly()
                return
            }
            Task { [weak self] in
                if !attached { await sleep(Self.attachRetryDelay) }
                guard let self, myGen == self.gen, !self.stopped else {
                    kept?.close()
                    return
                }
                await self.fullStart(keeping: kept)
            }
        }
        guard let id = link.whenAttached(sessionID, goOn) else {
            // Nothing to wait for: no socket stays open over the pause.
            dropEarly()
            Task { [weak self] in
                await sleep(Self.attachRetryDelay)
                guard let self, myGen == self.gen, !self.stopped else { return }
                await self.fullStart()
            }
            return
        }
        attachWait = id
        Task {
            await sleep(Self.attachWaitCap)
            goOn(false)
        }
    }

    /// Ends a wait for the session's attach without going on: the stream has moved on.
    private func endAttachWait() {
        attachWaitSerial += 1
        dropEarly()
        guard let id = attachWait else { return }
        attachWait = nil
        link.cancelAttachWait(id)
    }

    private func blockCall(_ method: String, args: JSONObject = [:]) async throws -> JSONObject {
        let r = BlockCall.request(method, creator: creator, session: sessionID, block: blockID, args: args)
        return try await link.call(r.method, r.payload)
    }

    /// A write of `text` to the pane, as its creator takes it.
    private func writeRequest(_ text: String) -> (method: String, payload: JSONObject) {
        BlockCall.request("com.superlogical.terminal.write", creator: creator, session: sessionID, block: blockID,
                          args: ["data": text])
    }

    /// The screen and the newest scrollback as escape sequences (`format` vt).
    /// A long history is cut to its last `snapshotLimit` bytes, keeping the leading palette.
    private func readScreen() async throws -> String {
        var args: JSONObject = ["format": "vt", "max_bytes": 65_536]
        for k in ["extra_charsets", "extra_cursor", "extra_hyperlink", "extra_keyboard", "extra_kitty_keyboard",
                  "extra_modes", "extra_palette", "extra_protection", "extra_scrolling_region", "extra_style", "extra_tabstops"] {
            args[k] = true
        }
        let r = try await blockCall("com.superlogical.terminal.format", args: args)
        var content = r.str("content") ?? ""
        guard let id = r.int("id") else { return content }
        let total = r.int("total") ?? 0
        var offset = content.utf8.count
        var skipPartialLine = false
        if total - offset > Self.snapshotLimit {
            content = Self.leadingOSC(content) + "\u{1b}[0m"
            offset = total - Self.snapshotLimit
            skipPartialLine = true
        }
        var tail = try await BlobChunks.read(from: offset, total: total) { [self] offset, size in
            try await blockCall("com.superlogical.terminal.blob_read", args: ["id": id, "offset": offset, "max_bytes": size])
        }
        // By scalars: "\r\n" is one `Character`, which is not "\n".
        if skipPartialLine, let nl = tail.unicodeScalars.firstIndex(of: "\n") {
            tail = String(tail.unicodeScalars[tail.unicodeScalars.index(after: nl)...])
        }
        return content + tail
    }

    /// The OSC sequences (palette and the like) at the start of a vt snapshot.
    private static func leadingOSC(_ s: String) -> String {
        let u = Array(s.utf8)
        var i = 0
        while i + 1 < u.count, u[i] == 0x1b, u[i + 1] == 0x5d {
            var j = i + 2
            var next = -1
            while j < u.count {
                if u[j] == 0x07 { next = j + 1; break }
                if u[j] == 0x1b, j + 1 < u.count, u[j + 1] == 0x5c { next = j + 2; break }
                j += 1
            }
            guard next > 0 else { break }
            i = next
        }
        return String(decoding: u[0..<i], as: UTF8.self)
    }

    private func openData(hello: [UInt8], gen myGen: Int, fresh: Bool, collectSnapshot: Bool = false, isFirst: Bool = false) async throws {
        // The host's one gate: no data socket while its control connection has no welcome, in
        // the background, or before that connection's verdict after it. A host that is backing
        // off, dormant or held is asked by the control connection alone.
        guard mayOpen else { throw RexError.unsent("not connected") }
        let socket = try dial()
        try await handshake(opens(socket, fresh: fresh), hello: hello, gen: myGen, fresh: fresh, collectSnapshot: collectSnapshot, isFirst: isFirst)
    }

    /// Sends `hello` on an open socket and takes the answer. The socket is one opened for it
    /// just now, or a fresh start's early socket, whose deadline has been running since it
    /// opened and whose first message is already being waited for. `isFirst`: the first HELLO of a start.
    private func handshake(_ opened: OpenedSocket, hello: [UInt8], gen myGen: Int, fresh: Bool, collectSnapshot: Bool, isFirst: Bool) async throws {
        let socket = opened.socket, clock = opened.clock
        if let older = handshakeClock {
            older.leave()
            older.endSocket()
        }
        handshakeClock = clock
        ws = socket
        times.hello = now()
        askedForScreen = isFirst && !inFlight ? now() : nil
        defer { if handshakeClock === clock { handshakeClock = nil } }
        do {
            // `stop()` or `restart()` may run during either wait. A handshake that finishes
            // after that must change nothing.
            let first = opened.first
            let answer = try await clock.run { [weak self] in
                try await socket.send(Data(hello))
                guard let self, myGen == self.gen, !self.stopped else { throw CancellationError() }
                if let first { return try await first.value.get() }
                return try await socket.receive()
            }
            guard let d = answer else { throw RexError.local("bad handshake") }
            if askedForScreen != nil, let left = socket.firstLeft { askedForScreen = left }
            try acceptWelcome([UInt8](d), gen: myGen, fresh: fresh, collectSnapshot: collectSnapshot)
        } catch {
            // Whatever moved the stream on has ended the socket, and so has the deadline.
            if ws === socket {
                ws = nil
                if !clock.expired { clock.endSocket() }
            }
            throw error
        }
        receive(socket, gen: myGen)
    }

    /// Takes the server's answer to a HELLO or RESUME. Throws `Refused` for a REJECT, and
    /// `CancellationError`, with nothing changed, if the stream was stopped or restarted since
    /// `myGen`. (Internal for tests.)
    func acceptWelcome(_ b: [UInt8], gen myGen: Int, fresh: Bool, collectSnapshot: Bool) throws {
        guard myGen == gen, !stopped else { throw CancellationError() }
        // A REJECT gets its own error (a busy terminal is retried); `DataFrame` checks the rest.
        if b.first == 0x82 {
            let reason = b.count > 1 ? b[1] : 0
            link.note(.streamRefused(resume: !fresh, reason: reason))
            throw Refused(reason: reason)
        }
        let welcome = try DataFrame.welcome(b)
        times = socketTimes
        times.welcome = now()
        token = welcome.token
        welcomedGeneration = link.clientGeneration
        resumeWindow = .milliseconds(Int64(welcome.resumeWindowMs))
        droppedAt = nil
        lastByte = now()
        // A resume keeps its filter: it may be partway through the snapshot or a message.
        if fresh { beginStream(nonce: welcome.nonce, collectSnapshot: collectSnapshot) }
        if snapshotState == .none, !owesScreenRead { owesFirstScreen = false }
        isOpening = false
        failedStarts = 0
        attachRetries = 0
        live = true
        sink?.streamStatus(.live)
        // A resume goes on where it stopped, and a stream without a snapshot was just seeded:
        // what the server has kept for it is the last thing it owes. Unless a snapshot is still to
        // come, or its rest is: its end is that (`handleSnapshot`), or the read that stands in for
        // it. An owed screen read runs now, and the fence waits for it.
        if owesScreenRead {
            owesScreenRead = false
            readScreenAndRedraw()
        } else {
            arriveIfCurrent()
        }
        if snapshotState != .none { runSilenceWatch() }
    }

    /// Reads the socket until it fails or the stream moves on (`gen`). While reading is paused
    /// it asks for nothing (`pauseReading()`).
    private func receive(_ socket: any StreamSocket, gen myGen: Int) {
        Task { [weak self] in
            while true {
                // Holds the stream while it waits: a paused stream lives until it is resumed
                // or stopped.
                await self?.waitToRead(gen: myGen)
                let message: Data?
                do {
                    message = try await socket.receive()
                } catch {
                    self?.handleDataDrop(socket, gen: myGen)
                    return
                }
                guard let self, myGen == self.gen else { return }
                guard let message else { continue }
                // Counted as it is used: a RESUME must give exactly the bytes taken so far.
                self.received += UInt64(message.count)
                self.heardSomething()
                self.consume(message)
                // The sink may have stopped or restarted the stream from inside a callback.
                guard myGen == self.gen else { return }
            }
        }
    }

    /// A fresh stream starts: byte count zero and a new filter. (Internal for tests.)
    func beginStream(nonce nn: UInt64, collectSnapshot: Bool) {
        nonce = nn
        snapshotSerial += 1
        owesScreenRead = false
        received = 0
        sizesSaid = 0
        sizeMoved = true
        filter = APCFilter(nonce: nn, passesSnapshot: collectSnapshot)
        snapshotState = collectSnapshot ? .awaiting : .none
    }

    /// Splits a chunk of the stream and passes it on. (Internal for tests.)
    func consume(_ chunk: Data) {
        guard filter != nil else { return }
        let sink = self.sink
        // A sink may call `stop()`, `restart()` or `resync()` from inside any of these calls.
        // The rest of the chunk then belongs to a stream that is over, and none of it is passed on.
        let myGen = gen
        consuming = true
        defer { consuming = false }
        // In order: a resize applies between the bytes written before and after it.
        let fence = self.fence
        filter!.process(chunk, snapshot: { part in
            guard self.gen == myGen else { return false }
            fence.changed()
            return self.handleSnapshot(part, sink: sink)
        }, output: { out in
            guard self.gen == myGen else { return }
            fence.output()
            // While a resync reads the screen, this output is dropped (see `resync()`).
            if !self.resyncing { sink?.streamFeed(out) }
        }, message: { m in
            guard self.gen == myGen else { return }
            let c = m.int("cols") ?? self.serverCols, r = m.int("rows") ?? self.serverRows
            let resizes = m.str("type") == "resize", moves = resizes && (max(c, 2), max(r, 2)) != (self.serverCols, self.serverRows)
            if moves { self.sizeMoved = true }
            if resizes, let me = self.link.clientID, m["owner"] as? String == me {
                // A size the pane didn't have makes the program redraw.
                fence.resizeEchoed(changedSize: moves)
            } else {
                fence.changed()
            }
            // The first message follows the snapshot. If the snapshot went unused, the screen
            // is read from here.
            if self.snapshotState == .refused {
                self.snapshotState = .none
                self.readScreenAndRedraw()
            }
            switch m.str("type") {
            case "resize":
                self.sizesSaid += 1
                self.owner = m["owner"] as? String
                self.serverCols = max(c, 2); self.serverRows = max(r, 2)
                self.cellPixels = CellPixels(m)
                sink?.streamResized(cols: self.serverCols, rows: self.serverRows, owner: self.owner)
            case "theme":
                sink?.streamTheme(m)
            case "child_exited":
                sink?.streamExited(code: m.int("exit_code"))
            default: break
            }
        })
        if snapshotEnded {
            snapshotEnded = false
            if gen == myGen { arriveWithSnapshot() }
        }
        fence.look()
    }

    private func handleDataDrop(_ socket: any StreamSocket, gen myGen: Int) {
        guard !stopped, myGen == gen else { return }
        endSnapshotTurn()
        live = false
        cutRead()
        check = nil
        if ws === socket { ws = nil }
        let code = socket.closeCode
        // The server ends a moving tab's streams through the session it leaves: the move's end
        // says what comes next (`moved(to:)`, `moveFailed()`). The screen stays, behind the fence.
        if isMoving {
            raiseFence()
            droppedAt = now()
            dropWhileMoving = code
            return
        }
        if code == 4000, wasShown, closesMayBeMoves() { return holdClose(code: code, gen: myGen) }
        afterDrop(code: code, gen: myGen)
    }

    /// A close where the server moves tabs between sessions: another client's move ends the
    /// streams opened through the session the tab leaves with the same status as a close, and
    /// says where the tab went only on the control connection. The pane waits as a moving one
    /// does (the fence up, the screen kept, nothing new shown), for `closeHold` at most; then it
    /// ends as any closed pane.
    private func holdClose(code: Int, gen myGen: Int) {
        raiseFence()
        droppedAt = now()
        isMoving = true
        dropWhileMoving = code
        closeHeld = true
        let sleep = self.sleep
        Task {
            await sleep(Self.closeHold)
            guard myGen == self.gen, !self.stopped, self.closeHeld else { return }
            self.moveFailed()
        }
    }

    /// The stream moves on while a close waits (`holdClose`): the wait is over, or every later
    /// drop would be taken for the move's. The server has ended that stream, so no RESUME.
    private func endCloseHold() {
        guard closeHeld else { return }
        closeHeld = false
        isMoving = false
        dropWhileMoving = nil
        token = nil
    }

    /// What a drop of the data socket leads to: the end of a closed pane, else a RESUME or a
    /// fresh start.
    private func afterDrop(code: Int, gen myGen: Int) {
        if code == 4000 {
            token = nil
            owesFirstScreen = false
            closed = true
            revokeInterrupts()
            // What was typed for a pane that is gone is dropped, and the user is told.
            if inputWaits { dropWaiting(.paneChanged) } else { inputQueue = [] }
            endFence()
            sink?.streamStatus(.ended("pane closed"))
            _ = unseenEnds()
            return
        }
        // 1013: the server dropped the stream (e.g. too much output piled up); a resume can't work.
        if code == 1013 { token = nil }
        if unseenEnds() { return }
        raiseFence()
        sink?.streamStatus(.reconnecting)
        droppedAt = now()
        let sleep = self.sleep, delay = resumeDelay
        Task {
            if self.resumes {
                await sleep(delay)
                guard myGen == self.gen, !self.stopped else { return }
                // Asked again after the pause: a welcome may have said meanwhile that the
                // client, and its streams with it, left the server.
                await self.resumeOrStart(gen: myGen)
            } else {
                guard myGen == self.gen, !self.stopped else { return }
                await self.fullStart()
            }
        }
    }

    /// One RESUME. It needs no ticket, but it is not tried while the host's control connection
    /// has no welcome, nor in the background, nor after it before that connection has answered:
    /// the control connection alone asks a host that may be away, on its schedule, and the
    /// stream waits for it with its token kept (`controlConnected()` or `controlAnswered()`
    /// resumes if the server can still have the stream). If the RESUME fails, for any reason (a stale
    /// token, a byte count the server doesn't accept), a fresh start follows, which reads the
    /// whole screen again. There is no second RESUME: after a refusal the server has ended the
    /// stream.
    private func resume(gen myGen: Int) async {
        guard myGen == gen, !stopped, let tok = token else { return }
        guard mayOpen else { waitForControl(); return }
        if !isOnScreen {
            guard await takesTurn(gen: myGen) else { return }
            // The wait may have been longer than the server keeps the stream.
            guard resumes else {
                endSnapshotTurn()
                if unseenEnds() { return }
                return await fullStart()
            }
        }
        do {
            try await openData(hello: DataFrame.resumeHello(token: tok, received: received), gen: myGen, fresh: false)
            if myGen == gen { endSnapshotTurn() }
        } catch {
            // Not after `stop()`, and not on top of a newer start.
            guard myGen == gen, !stopped else { return }
            endSnapshotTurn()
            // No answer in time is not a refusal: the server may still have the stream.
            if error is HandshakeTimeout { return resumeTimedOut(gen: myGen) }
            if error is Refused { token = nil }
            if unseenEnds() { return }
            await fullStart()
        }
    }

    // MARK: Input

    // What `com.superlogical.terminal.write` gives us to work with (Rex API revision 14):
    //
    // - It takes `data`, a string, and nothing else. JSON strings hold Unicode text, so only
    //   valid UTF-8 can be typed; there is no bytes or base64 form.
    // - It has no sequence number or idempotency key, and the server doesn't order block methods:
    //   "To type text in two calls, wait for the first call's response before you send the second".
    //   `client.key` and `client.action` do run in the order they arrive, but not relative to a
    //   write.
    //
    // So input and the server actions bound to keys go through one queue, in the order they were
    // made, one request at a time, and each is sent at most once after it has left this client:
    //
    // - Not sent (no connection, or the socket didn't take the message; `RexError.neverSent`):
    //   the item stays at the front and goes out when the control connection is back, over the screen it
    //   was typed at (`goesAgain`). One that had its turn and was refused here (`Outdated`) never does.
    // - Refused by the server (the pane closed, say): dropped; sending it again can't help.
    // - Sent, and the connection broke before the answer: nobody can know whether the server ran
    //   it. Sending it again could run `rm x⏎` twice, which is worse than losing a keystroke the
    //   user can see is missing and type again. So it is dropped, together with everything that
    //   was queued behind it (typed on the assumption that it had arrived), and the user is told
    //   (`onActionFailed`).
    //
    // A message and its Return (`send(_:thenAlone:)`) take several writes and have one fate
    // (`Message`): once a piece of it failed or was dropped, nothing further of it is sent. If a
    // piece had arrived, what was queued behind it goes too: a Return there would run the half line.

    /// Something to send.
    private struct InputItem {
        enum Body {
            case text(String)
            case work(Work)
        }
        var body: Body
        /// The sequence number of the last input call it holds.
        var through: Int
        /// The message a text is a piece of. A message's pieces stand together in the queue and are never
        /// joined with each other or with what is typed around them.
        var message: Message?
        /// Ctrl-C, typed as that behind a fence (`InterruptKey`), and whether it goes though the fence is up (`letPast`).
        var isInterrupt = false
        var passes = false
        /// Since when it waits behind a fence, if it was the first there. It keeps that when it comes back
        /// to the queue unsent, so nothing renews its deadline.
        var waits: ContinuousClock.Instant?

        /// Text that describes a place on the screen (`send(report:)`). It goes at once or not at all.
        var isReport = false

        /// Text that was typed.
        var isText: Bool { if case .text = body { !isReport } else { false } }
        var isFocusReport: Bool { if case .work(let work) = body { work.focusReport } else { false } }
        /// `sendOnce`, or a report of its own: whoever sent it hears what became of it.
        var goesOnce: Bool { if case .work(let work) = body { work.once != nil } else { false } }
        /// The fence judges it. A report is nothing typed.
        var isJudged: Bool { !passes && !isFocusReport && !isReport }

        /// Whether what comes as `other` goes in one write with it.
        func joins(_ other: InputItem) -> Bool {
            (isText && other.isText || isReport && other.isReport) && message == nil && other.message == nil
                && isInterrupt == other.isInterrupt && passes == other.passes
        }
    }
    /// One thing to send, however many writes it takes, and who hears what became of it.
    @MainActor
    private final class Message {
        private var ended: (@MainActor (Delivery) -> Void)?
        private let still: (@MainActor () -> Bool)?
        /// The server took a piece of it.
        var arrived = false
        /// What was left of it was dropped while a piece was out: that piece's answer ends it.
        var cut = false

        init(still: (@MainActor () -> Bool)?, ended: @escaping @MainActor (Delivery) -> Void) {
            self.still = still
            self.ended = ended
        }

        /// Its sender still wants it sent. Asked right before each piece leaves.
        var isWanted: Bool { still?() ?? true }

        /// It is over; only the first word counts. A message that stops after a piece of it
        /// arrived was neither unsent nor refused.
        func ends(_ delivery: Delivery) {
            let tell = ended, stopped = delivery == .unsent || delivery == .refused
            ended = nil
            tell?(arrived && stopped ? .partial : delivery)
        }
    }
    /// A server call bound to a key (`client.action`, `client.key`), or a write of its own.
    private struct Work {
        let method: String
        let payload: JSONObject
        /// The action's id, for the notice when it fails; nil for a forwarded key.
        var action: String?
        /// The name a palette pick gave it, for the same notice.
        var title: String? = nil
        /// Picked from the palette: dropped, never sent later, if it can't leave now.
        var fromPalette = false
        /// Told once how the call ended: true when the server answered without an error. Not
        /// called for work that `stop()` dropped.
        var ended: (@MainActor (Bool) -> Void)?
        /// Set for input that goes once or not at all (`sendOnce`): told how it ended, always,
        /// and never reported through `onActionFailed`.
        var once: (@MainActor (Delivery) -> Void)?
        /// The terminal said it by itself (`isFocusReport`): losing it leaves nothing half typed.
        var focusReport = false
        /// Runs as its turn comes, and the request waits for it.
        var first: (@MainActor () async throws -> Void)?
        /// Asked as the last thing before the request leaves: false drops it, unsent.
        var leaves: (@MainActor () -> Bool)?
        /// Hears the answer, before the next item's turn.
        var then: (@MainActor (JSONObject) async -> Void)?
    }
    private enum Fate { case unsent, refused, unknown }
    /// The pane or the connection changed between an item's turn and its request: dropped, whoever asked.
    private struct Outdated: Error {}
    /// What input made now would be meant for.
    public var inputStamp: InputStamp {
        InputStamp(raises: fence.raises, fenced: fence.isUp, connection: connectEpoch, connected: link.isConnected, input: inputEpoch, losses: losses)
    }

    /// What is still to send, oldest first. Text typed in a row is one item.
    private var inputQueue: [InputItem] = [] { didSet { inputChanged() } }
    /// True while an item's request is out; the next one waits for it.
    private var inFlight = false { didSet { inputChanged() } }
    /// True while input is on its way: an item's request is out, or items wait to go. What waits for
    /// the fence is not on its way. Read-only for others: a long read on the same connection waits for it
    /// (`RexControl.inputActivity`).
    public private(set) var hasPendingInput = false

    private func inputChanged() {
        let pending = inFlight || !inputQueue.isEmpty && !fence.isUp
        guard pending != hasPendingInput else { return }
        hasPendingInput = pending
        control.inputActivity.set(self, pending: pending)
    }

    private var flightID = 0
    /// Whether the request in flight is a write of typed text.
    private var textIsOut = false
    /// The message whose piece left last; it is out while `inFlight`.
    private var messageOut: Message?
    /// The fence and the client as the item that left last had its turn.
    private var turn = (fence: 0, client: 0)
    /// The Ctrl-C that left last, let past the fence, may still go (`revokeInterrupts`).
    private var passIsOut = false
    /// Counts `stop()`s. An answer for an item sent before the last one changes nothing.
    private var inputEpoch = 0
    /// How often input was lost or arrived in part (`InputStamp`).
    private var losses = 0
    /// A slow action (a Lua function may run for seconds) holds typing back at most this long.
    /// A write (`sendOnce`, a report of its own) holds it until its answer, as typed text does.
    var actionHold: Duration = .milliseconds(1500)

    /// Types `bytes` into the terminal. Returns false if they were dropped, which happens in two
    /// cases: the stream is stopped, or the bytes aren't valid UTF-8.
    ///
    /// `terminal.write` takes a JSON string, so bytes that aren't UTF-8 can't be sent at all, and
    /// decoding them loosely would type U+FFFD (three other bytes) in their place: a report the
    /// program then reads as garbage. They are legacy encodings a program must ask for (an X10
    /// mouse report past column 95, 8-bit meta keys). The whole call is dropped instead, so a
    /// caller passes one key, report or paste per call. The mouse encoder uses the SGR or UTF-8
    /// format whenever the program has asked for one, and both are plain UTF-8.
    ///
    /// Keys typed while a request is out go together right after it. Input typed without a
    /// connection waits and goes out, in order, once the server is back, if the screen is the same
    /// then (`dropWaiting`). Text longer than one write may carry (a paste) goes as consecutive
    /// writes, each after the one before it was answered (`cutFront`). See the note above for what
    /// happens when the connection breaks in the middle of a write: it drops the rest of a long
    /// paste too.
    ///
    /// `edit`: the keyboard typed these bytes, so predicted echo may take several characters as
    /// typing (`EchoInputClassifier.classify(edit:)`). It changes nothing that is sent.
    @discardableResult
    public func send(_ bytes: [UInt8], edit: Bool = false) -> Bool {
        guard !bytes.isEmpty else { return true }
        guard wasShown, !isOver, let text = String(bytes: bytes, encoding: .utf8) else {
            onInputDropped?()
            return false
        }
        let key = InterruptKey(bytes)
        // A release goes where its press went, so no program hears of one without the other.
        if key == .release, lastInterrupt == .dropped {
            lastInterrupt = nil
            return false
        }
        // Before the press is asked: a fence that goes up here has let nothing past.
        fenceTyped()
        let follows = key == .release && lastInterrupt == .passed
        if key != nil { lastInterrupt = nil }
        let seq = noteInput(fence.isUp ? EchoInputClassifier.boundary(bytes)
                                : edit ? EchoInputClassifier.classify(edit: bytes) : EchoInputClassifier.classify(bytes))
        let passes = follows && mayInterrupt || key == .press && letPast()
        if key == .press { lastInterrupt = passes ? .passed : fence.isUp ? .waits : nil }
        guard passes || takesInput() else {
            if key == .press { lastInterrupt = .dropped }
            return true
        }
        append(InputItem(body: .text(text), through: seq, isInterrupt: key != nil && fence.isUp, passes: passes))
        return true
    }

    /// Types `bytes`, then `after`, if there is any, as a write of its own: it leaves once the write before it has
    /// been answered, and is never joined with it or with what is typed around them. Compose's
    /// message and its Return, so a program reads the two apart, or a paste that was asked about. Behind
    /// the fence they wait as typed keys do. Returns false when they were dropped.
    ///
    /// The two are one message with one fate, also when `bytes` takes several writes. `still` is
    /// asked in the turn each of its writes would leave, right before it does, however long the
    /// message waited (other input, a connection, the fence): false drops it there, `.unsent`
    /// when nothing of it had left. What is queued behind a message that stops goes with it, as
    /// it was typed assuming the message arrived. `ended` is told
    /// once what became of it, now or much later, and is the only one told: `.unsent` when it
    /// was dropped here (the fence, a queue that was emptied, a stream that stopped) and
    /// `.refused` when the server took none of it, `.partial` when that happened after a piece
    /// had arrived. The rest of a message that stopped is never sent, above all not its Return,
    /// which would answer whatever is on screen.
    @discardableResult
    public func send(_ bytes: [UInt8], thenAlone after: [UInt8], still: (@MainActor () -> Bool)? = nil,
                     ended: @escaping @MainActor (Delivery) -> Void = { _ in }) -> Bool {
        guard wasShown, !isOver, !(bytes.isEmpty && after.isEmpty), let text = String(bytes: bytes, encoding: .utf8), let tail = String(bytes: after, encoding: .utf8) else {
            onInputDropped?()
            ended(.unsent)
            return false
        }
        fenceTyped()
        guard takesInput() else {
            ended(.unsent)
            return false
        }
        let message = Message(still: still, ended: ended)
        // Both are queued before anything leaves: the first answer may come at once.
        let kind = fence.isUp ? EchoInputClassifier.boundary(bytes) : EchoInputClassifier.classify(bytes)
        if !text.isEmpty { inputQueue.append(InputItem(body: .text(text), through: noteInput(kind), message: message)) }
        if !tail.isEmpty { inputQueue.append(InputItem(body: .text(tail), through: noteInput(EchoInputClassifier.boundary(after)), message: message)) }
        armWait()
        pump()
        return true
    }

    /// Whether something waits in the queue that isn't a focus report alone.
    private var queueHoldsInput: Bool { inputQueue.contains { !$0.isFocusReport } }

    /// Whether something waits there for the fence to judge it.
    private var inputWaits: Bool { inputQueue.contains(where: \.isJudged) }

    /// Whether a message in the queue has a piece that arrived or is out.
    private var queueHoldsBegunMessage: Bool {
        inputQueue.contains { item in
            guard let message = item.message else { return false }
            return message.arrived || isOut(message)
        }
    }

    private func isOut(_ message: Message) -> Bool { inFlight && messageOut === message }

    /// Bytes for the program that describe a place or a state of the screen, not a key: a
    /// mouse or wheel report, a focus report, a tap that moves the cursor. They are right only
    /// for the screen they were made on, so while it isn't current they are dropped, never held, and nobody is
    /// told. They go in a write of their own, apart from what is typed. A focus report is dropped only behind a
    /// fence that shows. Returns false when they were dropped.
    @discardableResult
    public func send(report bytes: [UInt8]) -> Bool {
        // Losing one loses nothing typed, so it never goes as text.
        if Self.isFocusReport(bytes) { return send(report: bytes, left: {}) }
        guard isCurrent, let text = String(bytes: bytes, encoding: .utf8) else { return false }
        append(InputItem(body: .text(text), through: noteInput(EchoInputClassifier.boundary(bytes)), isReport: true))
        return true
    }

    /// The pane came to the front or left it: the one report that nobody's hand made. It changes
    /// nothing in what a program is being told, unlike a click or a wheel turn.
    public static func isFocusReport(_ bytes: [UInt8]) -> Bool {
        bytes == [0x1b, 0x5b, 0x49] || bytes == [0x1b, 0x5b, 0x4f]
    }

    /// Something is typed, or still waits to leave. If the screen it was typed at isn't current, the fence
    /// shows from here on, so it goes only if this is the screen in the end.
    private func fenceTyped() {
        if fence.isUp { holdScreen() } else if live, !link.isConnected { raiseFence() }
    }

    /// Whether what is typed now may go or wait. If not it is lost, and the user is told once.
    private func takesInput() -> Bool {
        guard fence.isUp, !fence.takesInput else { return true }
        onInputDropped?()
        dropWaiting(fence.hasLeftScreen ? .paneChanged : nil)
        return false
    }

    /// What waits goes only over the screen it was typed at, as the sink kept it on show. A program that only
    /// redrew, for our resize or for nothing, shows that one again. Bytes encoded under the old screen's
    /// modes are never sent to a new one.
    private func judgeWaiting() {
        guard inputWaits, !(fence.takesInput && sink?.streamShowsScreenItHeld() == true) else { return }
        dropWaiting(.paneChanged)
    }

    /// All that waits behind the fence ends, and what is typed until the fence is down is lost as well, for it
    /// was typed behind that. The user is told once for all of it, unless a message that had begun to leave
    /// says itself what became of it. `why` is told by whether something came, if nobody knows better.
    private func dropWaiting(_ why: Notice? = nil) {
        let tells = !fence.hasRefused && !queueHoldsBegunMessage
        if inputWaits { dropQueue(ended: true, echo: .fence) } else { echoCleared(.fence) }
        fence.refuse()
        if tells { say(why ?? (fence.hasChanged ? .paneChanged : .stillReconnecting)) }
    }

    /// The fence whose batch has a deadline (`armWait`), and the count of deadlines. Only the newest ends one.
    private var waitEpoch = -1
    private var waitSerial = 0

    /// What waits behind the fence has the connect deadline of the path the phone is on, from its first key.
    private func armWait() {
        guard fence.isUp, let first = inputQueue.firstIndex(where: \.isJudged) else { return }
        let now = self.now(), since = inputQueue[first].waits ?? now
        inputQueue[first].waits = since
        guard waitEpoch != fence.epoch else { return }
        waitEpoch = fence.epoch
        waitSerial += 1
        let mine = fence.epoch, serial = waitSerial, sleep = self.sleep, left = since + .seconds(control.dataHandshakeWait.seconds()) - now
        Task { [weak self] in
            await sleep(left)
            guard let self, self.fence.epoch == mine, self.waitSerial == serial, self.inputWaits else { return }
            self.dropWaiting()
        }
    }

    /// What became of the last Ctrl-C typed behind this fence, for the release that follows it.
    private enum Interrupt { case waits, passed, dropped }
    private var lastInterrupt: Interrupt?

    /// Whether a Ctrl-C that the fence let past may go now: over a screen, with a connection, and with nothing
    /// owed but the pong.
    private var mayInterrupt: Bool { fence.letsInterrupt && link.isConnected && owesNothing && !keptFrame }

    /// The permission of `letPast` is for one fence and one client, and until the next boundary. What had it
    /// waits like any key from here on, and its release with it. A press that was dropped still takes its
    /// release along.
    private func revokeInterrupts() {
        for i in inputQueue.indices where inputQueue[i].passes { inputQueue[i].passes = false }
        passIsOut = false
        if lastInterrupt != .dropped { lastInterrupt = inputQueue.contains(where: \.isInterrupt) ? .waits : nil }
    }

    /// Whether Ctrl-C, and nothing else, may go now though the fence is up: it has waited for its pong for a
    /// while, and output came all the same. A program that never pauses can keep the pong behind megabytes.
    /// Those that wait already go with it. Whatever else was typed before it is dropped.
    private func letPast() -> Bool {
        guard mayInterrupt, let check,
              received != check.from, now() - check.began >= Self.interruptWait else { return false }
        if inputQueue.contains(where: { $0.isJudged && !$0.isInterrupt }) { dropWaiting() }
        for i in inputQueue.indices { inputQueue[i].passes = true }
        // Nothing waits any more, and what is typed from here on has a deadline of its own.
        waitEpoch = -1
        return true
    }

    /// Queues `item` last, or, if the fence lets it past, ahead of what waits for that.
    private func append(_ item: InputItem) {
        let end = item.passes ? inputQueue.firstIndex { !$0.passes } ?? inputQueue.count : inputQueue.count
        if end > 0, inputQueue[end - 1].joins(item), case .text(let have) = inputQueue[end - 1].body, case .text(let text) = item.body {
            inputQueue[end - 1].body = .text(have + text)
            inputQueue[end - 1].through = item.through
        } else {
            inputQueue.insert(item, at: end)
        }
        armWait()
        pump()
    }

    @discardableResult
    public func send(text: String) -> Bool { send(Array(text.utf8)) }

    /// The one gate between the queue and the socket: nothing leaves while the screen may be behind, but for a
    /// Ctrl-C that may pass (`letPast`). Asked as an item's turn comes, and again right before a request that
    /// didn't leave in that turn.
    private func mayLeave(_ item: InputItem) -> Bool {
        link.isConnected && (isCurrent || item.passes && mayInterrupt)
    }

    /// Sends the next item, unless one is out, the queue is empty or the gate is shut (`mayLeave`). What opens
    /// that pumps again: `controlConnected()`, and the fence as it comes down. So does the end of a write that went
    /// to this pane past its stream (`InputActivity.writePast`): Rex orders no two writes that are out together.
    ///
    /// A write of text is handed to the socket before this returns (`StreamLink.start`), so it
    /// doesn't wait for a task to start, and nothing can change between its turn and its request.
    /// Where the link can't take it now, and for every item that isn't text, the request starts in
    /// a task (`request`), and goes only if nothing changed since its turn. Either way the item is in
    /// flight before its request starts, and its end goes through `finished`.
    func pump() {
        guard !inFlight, !isOver, let first = inputQueue.first else { return }
        if inputWaits { fenceTyped() }
        guard !control.inputActivity.isWrittenPast(blockID) else { return }
        guard mayLeave(first) else { return }
        if let message = first.message, !message.isWanted {
            dropFirst(message)
            // From the top: whoever heard that it ended may have sent something.
            return pump()
        }
        // In flight first, so the stream never looks idle between the two.
        inFlight = true
        cutFront()
        let item = inputQueue.removeFirst()
        textIsOut = item.isText
        messageOut = item.message
        turn = (fence.epoch, link.clientGeneration)
        passIsOut = item.passes
        leftThrough = item.through
        flightID += 1
        let id = flightID, epoch = inputEpoch
        if let observer = writeObserver { observer.left(through: seq(item)) }
        switch item.body {
        case .text(let text):
            textLeaves(text)
            // The round trip runs from here, so time spent waiting in the queue never counts.
            // Without a gate nothing is timed.
            let timed = echoGate.map { _ in Flight(started: echoNow(), syncMark: syncCalls?.mark) }
            let ended: @MainActor (Error?) -> Void = { failure in
                if failure == nil { self.onWritten?() }
                if epoch == self.inputEpoch { self.textEnded(text, delivered: failure == nil) }
                self.finished(item, failure: failure, id: id, epoch: epoch, timed: timed)
            }
            let write = writeRequest(text)
            if link.start(write.method, write.payload, answer: { reply in
                if case .failure(let error) = reply { ended(error) } else { ended(nil) }
            }) { return }
            var work = Work(method: write.method, payload: write.payload)
            if let message = item.message { work.leaves = { message.isWanted } }
            request(item, work, ended)
        case .work(let work):
            request(item, work) { self.finished(item, failure: $0, id: id, epoch: epoch) }
            // Typing goes on after `actionHold` even if the action hasn't answered. Not behind a
            // write: Rex doesn't order writes, so the next one could overtake it.
            guard work.once == nil else { return }
            let sleep = self.sleep, hold = actionHold
            Task { [weak self] in
                await sleep(hold)
                guard let self, self.inFlight, self.flightID == id else { return }
                self.inFlight = false
                self.pump()
            }
        }
    }

    /// Makes the request of `item`, whose turn it is, in a task. Whatever it waited for, the gate is asked last.
    private func request(_ item: InputItem, _ work: Work, _ ended: @escaping @MainActor (Error?) -> Void) {
        let stamp = inputStamp
        Task {
            do {
                try await work.first?()
                guard self.inputStamp == stamp, !item.passes || self.passIsOut, self.mayLeave(item) else { throw Outdated() }
                if let leaves = work.leaves, !leaves() { throw RexError.unsent("no longer wanted") }
                let reply = try await self.link.call(work.method, work.payload)
                await work.then?(reply)
                ended(nil)
            } catch { ended(error) }
        }
    }

    /// What is left of `message`, whose turn it is and nothing of which is out, never leaves, nor
    /// does what was typed behind it.
    private func dropFirst(_ message: Message) {
        while let next = inputQueue.first, next.message === message {
            inputQueue.removeFirst()
            echoCleared(.dropped, through: seq(next))
        }
        dropBehind(.dropped)
        onInputDropped?()
        message.ends(.unsent)
    }

    /// A write carries at most this much, the request's own bytes included, whatever the
    /// server's limit above it. `URLSessionWebSocketTask` sends a message whole, so the control
    /// connection's pings and their pongs wait behind it: 64 KiB keeps that wait short on a slow
    /// link (64 KiB, the smallest limit a server may set, takes 0.5 s at 1 Mbit/s, inside the
    /// pong's 2.5 s), and a paste goes as one write per answer.
    nonisolated static let writeMessageCap = 64 * 1024
    /// Room left in each write for what `writeEnvelope` can't know exactly.
    nonisolated static let writeMargin = 256

    /// The bytes of a `terminal.write` request for this pane around an empty `data`, with the
    /// longest request id there can be.
    private lazy var writeEnvelope: Int = {
        let write = writeRequest("")
        return JSONCodec.encode(["type": "request", "id": String(UInt64.max), "method": write.method,
                                 "payload": write.payload] as JSONObject).utf8.count
    }()

    /// How many bytes of JSON string one write's `data` may take (`WriteChunks.cost`).
    var writeBudget: Int {
        min(link.maxMessageBytes, Self.writeMessageCap) - writeEnvelope - Self.writeMargin
    }

    /// The number of the last input call of the item that left last.
    private var leftThrough = 0

    /// Text at the front of the queue that is too long for one write gives up its first piece,
    /// cut between grapheme clusters (`WriteChunks`); the rest stays at the front and goes once
    /// the piece is answered, as any next item does. Keys typed meanwhile join the rest, never
    /// the piece out. The piece acknowledges no input of its own (it carries the number of what
    /// left before it): only the write that ends the text does.
    private func cutFront() {
        guard let item = inputQueue.first, case .text(let text) = item.body,
              let cut = WriteChunks.cut(text, budget: writeBudget) else { return }
        var piece = item
        piece.body = .text(String(text[..<cut]))
        piece.through = min(leftThrough, item.through)
        inputQueue[0].body = .text(String(text[cut...]))
        inputQueue.insert(piece, at: 0)
    }

    /// What a write of typed text needs for its round-trip sample.
    private struct Flight {
        /// When it left (`echoNow`).
        let started: Double
        /// `CallGate.mark` when it left: nil while a sync read was out, or without a gate.
        let syncMark: Int?
    }

    /// The request for `item` ended. `timed` is set for a write of typed text when the server
    /// has an echo gate.
    private func finished(_ item: InputItem, failure: Error?, id: Int, epoch: Int, timed: Flight? = nil) {
        // False for an action that `actionHold` gave up waiting for: later items have gone out.
        let current = inFlight && flightID == id
        if current { inFlight = false }
        // An answer after `stop()` or `park()` says nothing about this pane's screen now, and
        // nothing about the link as it is now either: no sample, no word to the observer.
        if failure == nil, current, epoch == inputEpoch, timed != nil || writeObserver != nil {
            let now = echoNow()
            // A write that shared the connection with a sync's reads on a costly path timed our
            // own queue, not the network: it is no sample.
            if let timed, syncCalls.map({ $0.quiet(since: timed.syncMark) }) ?? true {
                echoGate?.sample(ms: (now - timed.started) * 1000, at: now)
            }
            // After the sample: it can turn the gate on, and an observer set there numbers the
            // input still queued.
            echoAnswered(through: acknowledged(by: item), at: now)
        }
        // Typed text that did not arrive, or may not have. Not text that goes again (below), which
        // a message never does.
        // One out at a `park()` was told of then (`dropInput`): what is typed since is not lost.
        let unsent = failure.map { Self.fate(of: $0) == .unsent } ?? false
        let again = unsent && current && !isOver && !(failure is Outdated) && goesAgain(item)
        if failure != nil, item.isText, epoch == inputEpoch, !again {
            onInputDropped?()
        }
        // It had its turn, and was refused before it left, or the link never took it and it may not go again.
        // A message that the link never took says so itself, and so does what goes once. A report says nothing.
        let refused = unsent && !again && epoch == inputEpoch && !item.isReport && !item.isFocusReport
            && (failure is Outdated || item.message == nil && !item.goesOnce)
        let why = refused && (!item.goesOnce || queueHoldsInput) ? dropTurned(item, current: current) : nil
        if let message = item.message,
           pieceEnded(of: message, item, failure: failure, live: current && epoch == inputEpoch) {
            if let why, !message.arrived { say(why) }
            if current { pump() }
            return
        }
        if case .work(let work) = item.body, let once = work.once {
            // Told whatever happened since, a `stop()` too: its request did leave, or didn't.
            let delivery = Delivery(failure: failure)
            // Nobody knows whether it ran: what was typed behind it goes, as for a key. A focus report leaves
            // nothing half typed.
            if delivery == .unknown, !work.focusReport, current, epoch == inputEpoch {
                dropBehind(.unknown)
            } else if failure != nil, epoch == inputEpoch {
                echoCleared(delivery == .unknown ? .unknown : .refused, through: acknowledged(by: item))
            }
            once(delivery)
            if let why { say(why) }
            if current { pump() }
            return
        }
        if case .work(let work) = item.body, epoch == inputEpoch || failure is Outdated { work.ended?(failure == nil) }
        // After `stop()` there is nothing to keep or to report; the queue is already empty.
        guard let failure, epoch == inputEpoch else {
            if current { pump() }
            return
        }
        if refused {
            if case .work(let work) = item.body, let action = work.action {
                onActionFailed?(.actionNotSent(action: action, title: work.title))
            } else if let why {
                say(why)
            }
            if current { pump() }
            return
        }
        if case .work(let work) = item.body, work.fromPalette {
            paletteWorkFailed(work, failure: failure, current: current, through: acknowledged(by: item))
            return
        }
        switch Self.fate(of: failure) {
        case .unsent where again:
            // It never left, so it goes first again, ahead of anything typed since. Its echo
            // arrives unpredicted: the merge moves the items' sequence ranges.
            echoCleared(.unsent)
            var item = item
            if let next = inputQueue.first, item.joins(next), case .text(let text) = item.body, case .text(let more) = next.body {
                item.body = .text(text + more)
                item.through = next.through
                inputQueue[0] = item
            } else {
                inputQueue.insert(item, at: 0)
            }
            revokeInterrupts()
            // Normally the connection is down, and a fence judges it with what is typed until the next one.
            // If the socket refused one message and the connection still stands, a fence does so all the same.
            if link.isConnected, !fence.isUp { ask(after: .reconnect) }
            pump()
            armWait()
        case .unsent, .refused:
            // Dropped: text writes go silently, so the guesses for them go too.
            echoCleared(.refused, through: acknowledged(by: item))
            if case .work(let work) = item.body, let action = work.action {
                onActionFailed?(Self.unsent(failure) ? .actionNotSent(action: action, title: work.title)
                                                     : .actionRefused(action: action, title: work.title, code: Self.code(failure)))
            }
            if current { pump() }
        case .unknown:
            if current { dropBehind(.unknown) } else { echoCleared(.unknown, through: seq(item)) }
            if case .work(let work) = item.body, let action = work.action {
                onActionFailed?(.actionLost(action: action, title: work.title))
            } else {
                onActionFailed?(.inputLost)
            }
            if current { pump() }
        }
    }

    /// Whether `item`, which the link never took, waits again, for the fence to judge it: not for another client,
    /// and only if the screen it was typed at was followed since, or is the one that the fence kept which went up
    /// while it was out. A Ctrl-C that was let past had its permission for that one time.
    private func goesAgain(_ item: InputItem) -> Bool {
        guard item.message == nil, !item.isReport, !item.passes, turn.client == link.clientGeneration else { return false }
        return fence.epoch == turn.fence || fence.isUp && fence.epoch == turn.fence + 1 && item.isText
    }

    /// `item` had its turn and never left, and goes no more. What was typed behind it goes with it, also what is
    /// typed from here on without a connection. Returns the notice for all of it, if nobody told the user yet.
    private func dropTurned(_ item: InputItem, current: Bool) -> Notice? {
        if live, !link.isConnected, !fence.isUp { raiseFence(quietly: true) }
        let why: Notice? = fence.isUp && fence.hasRefused ? nil : closed || isCurrent || fence.hasChanged ? .paneChanged : .stillReconnecting
        guard current else {
            echoCleared(.refused, through: acknowledged(by: item))
            return why
        }
        if item.isInterrupt { revokeInterrupts() }
        dropBehind(.dropped)
        if item.isInterrupt { lastInterrupt = .dropped }
        return why
    }

    /// A piece of `message` was answered, or failed. True when the message is over without having
    /// arrived whole: nothing further of it is sent, and it alone says so. `live`: the piece was
    /// the request in flight, and nobody stopped the stream since.
    private func pieceEnded(of message: Message, _ item: InputItem, failure: Error?, live: Bool) -> Bool {
        guard let failure else {
            message.arrived = true
            // The rest of it is next in the queue, unless that was dropped meanwhile.
            if message.cut {
                // What was typed since would run the part that arrived.
                if live { dropBehind(.dropped) }
                message.ends(.unsent)
            } else if inputQueue.first?.message !== message {
                message.ends(.delivered)
            }
            return false
        }
        let delivery = Delivery(failure: failure)
        if live {
            while let next = inputQueue.first, next.message === message { inputQueue.removeFirst() }
            // Also when none of it arrived: a Return typed behind it would run what stood there before.
            dropBehind(delivery == .unknown ? .unknown : .refused)
        }
        message.ends(delivery)
        return true
    }

    /// A palette pick that failed. One that never left is dropped, not queued for the next
    /// connection: the user picked it for now. One whose answer was lost ends quietly, as nobody
    /// knows whether it ran; what was typed behind it goes, as for a key.
    private func paletteWorkFailed(_ work: Work, failure: Error, current: Bool, through: Int) {
        let action = work.action ?? ""
        switch Self.fate(of: failure) {
        case .unsent:
            echoCleared(.refused, through: through)
            onActionFailed?(.actionNotSent(action: action, title: work.title))
        case .refused:
            echoCleared(.refused, through: through)
            onActionFailed?(.actionRefused(action: action, title: work.title, code: Self.code(failure)))
        case .unknown:
            if current { dropBehind(.unknown) } else { echoCleared(.unknown, through: through) }
        }
        if current { pump() }
    }

    private nonisolated static func unsent(_ error: Error) -> Bool { (error as? RexError)?.neverSent == true }
    private nonisolated static func code(_ error: Error) -> String { (error as? RexError)?.code ?? "" }

    private nonisolated static func fate(of error: Error) -> Fate {
        if error is Outdated { return .unsent }
        guard let e = error as? RexError else { return .unknown }
        if e.neverSent { return .unsent }
        return e.code == "client" ? .unknown : .refused
    }

    private func dropInput() {
        inputEpoch += 1
        // Nobody will hear how the write that is out ends.
        let outIsLost = inFlight && textIsOut
        dropQueue(echo: .stopped, lost: outIsLost)
        if outIsLost { onInputDropped?() }
    }

    /// What was typed behind input that is lost, or arrived in part, never goes without it.
    ///
    /// Every way a message is given up on ends here while the stream goes on, whole or in part.
    private func dropBehind(_ reason: EchoClearReason) {
        dropQueue(ended: true, echo: reason, lost: true)
    }

    /// Empties the queue: the one place that does. Input that goes once or not at all is told that
    /// it never left. Every guess goes with it (`echo` says why).
    ///
    /// Input dropped here counts as lost, whoever drops it, and nothing more is taken behind a fence that is
    /// up. So does input that is lost already (`lost`). A focus report alone is no input. A Ctrl-C that was
    /// let past the fence outlives what it cuts, unless the stream or the connection is over.
    private func dropQueue(ended: Bool = false, echo reason: EchoClearReason, lost: Bool = false) {
        let kept = reason == .stopped || reason == .unknown ? [] : inputQueue.filter(\.passes)
        let dropped = kept.isEmpty ? inputQueue : inputQueue.filter { !$0.passes }
        inputQueue = kept
        if lastInterrupt == .waits, dropped.contains(where: \.isInterrupt) { lastInterrupt = .dropped }
        // Before anyone is told: whoever read the pane before this and would type there now sees
        // that it changed.
        if lost || dropped.contains(where: { !$0.isFocusReport }) {
            control.inputActivity.noteTyped(in: blockID)
            losses += 1
            fence.refuse()
        }
        echoCleared(reason)
        if dropped.contains(where: \.isText) { onInputDropped?() }
        // A message that had begun to leave says so last: its warning stays on screen.
        var begun: Message?
        for item in dropped {
            switch item.body {
            case .text:
                guard let message = item.message else { break }
                // With a piece of it out, that piece's answer says what became of the message.
                if isOut(message) { message.cut = true } else if message.arrived { begun = message } else { message.ends(.unsent) }
            case .work(let work):
                work.once?(.unsent)
                // The fence dropped it while the stream goes on: whoever waits for it hears.
                if ended, work.once == nil { work.ended?(false) }
            }
        }
        begun?.ends(.unsent)
    }

    /// How input that goes once or not at all (`sendOnce`), or a message (`send(_:thenAlone:)`), ended.
    public enum Delivery: Equatable, Sendable {
        /// The server took it.
        case delivered
        /// It never left this client: nothing was typed.
        case unsent
        /// The server refused it (the pane is gone, say): nothing was typed.
        case refused
        /// It left and the connection broke before the answer: nobody knows whether it ran.
        case unknown
        /// A message of several writes: the first ones arrived, and the rest was dropped or
        /// refused and never goes. The program has a part of it, without its Return.
        case partial

        /// From what a call threw, or nil when it answered.
        public init(failure: Error?) {
            guard let failure else { self = .delivered; return }
            switch TerminalStream.fate(of: failure) {
            case .unsent: self = .unsent
            case .refused: self = .refused
            case .unknown: self = .unknown
            }
        }
    }

    /// Types `text` for someone who is not at this keyboard (an answer from the watch): now or
    /// not at all, and once. It waits its turn in the queue behind what was typed before it,
    /// but for `limit` at most: after that, and without a connection, it is dropped and never
    /// sent later, when what it answered may be gone. `ended` is told once how it went. Returns
    /// whether it was queued.
    ///
    /// `hold` is asked when its turn comes: it then waits that long before it writes, as the
    /// one request in flight, so what is typed meanwhile stays behind it. `still` is asked
    /// right before the write: false drops it, unsent. `settle` is waited out after the write, in
    /// the same turn: after an Esc, so a key typed right behind it is not read as Alt and that
    /// key. Typing waits behind it until it is answered, as behind any text.
    @discardableResult
    public func sendOnce(text: String, within limit: Duration = .seconds(4),
                         hold: (@MainActor () -> Duration)? = nil, still: (@MainActor () -> Bool)? = nil,
                         settle: Duration = .zero, ended: @escaping @MainActor (Delivery) -> Void) -> Bool {
        // It is not sent later either: what it answered may be gone.
        guard link.isConnected, !text.isEmpty, isCurrent else { ended(.unsent); return false }
        let latest = now() + limit, write = writeRequest(text)
        var work = Work(method: write.method, payload: write.payload)
        work.first = { [sleep, now] in
            guard now() <= latest else { throw RexError.unsent("too late") }
            if let wait = hold?(), wait > .zero { await sleep(wait) }
        }
        work.leaves = still
        work.then = { [sleep] _ in if settle > .zero { await sleep(settle) } }
        work.once = ended
        enqueue(work, kind: EchoInputClassifier.boundary(text.utf8))
        return true
    }

    /// A report as a write of its own, never joined with what was typed before or after it,
    /// with `left` told as its write leaves. It is dropped behind a fence that shows (false), waits for the
    /// socket's answer and for a connection, and is never sent again.
    @discardableResult
    public func send(report bytes: [UInt8], left: @escaping @MainActor () -> Void) -> Bool {
        guard wasShown, !isOver, !fence.isShown, !bytes.isEmpty, let text = String(bytes: bytes, encoding: .utf8) else { return false }
        let write = writeRequest(text)
        var work = Work(method: write.method, payload: write.payload)
        work.leaves = {
            left()
            return true
        }
        work.once = { _ in }
        work.focusReport = Self.isFocusReport(bytes)
        enqueue(work, kind: work.focusReport ? .focus : EchoInputClassifier.boundary(bytes), typing: !work.focusReport)
        return true
    }

    /// Queues `work` behind every key typed before it; keys typed after it wait for it. It is
    /// held, like typed text, until there is a connection to run it on.
    private func enqueue(_ work: Work, kind: @autoclosure () -> EchoInputKind = EchoInputClassifier.action, typing: Bool = true) {
        inputQueue.append(InputItem(body: .work(work), through: noteInput(kind(), typing: typing)))
        pump()
    }

    /// What started an action, as `client.action` reports it to the action (`ctx.origin`).
    public enum ActionOrigin: String, Sendable {
        case key, palette
    }

    /// Runs a block or configuration-file action on this pane (`client.action`), as a key binding
    /// does on the Mac. Returns the client actions the server asks this client to perform.
    ///
    /// It acts on the screen as it is now: while that isn't current (`isCurrent`) it is refused. From a key
    /// it waits in the queue like a keystroke. From the palette it goes now or not at all: one that can't
    /// leave is dropped, never sent later; its failure notices name it by `title`. `ended` is told once
    /// how the call ended (not for work that `stop()` dropped). `first` runs when its turn comes,
    /// and the call waits for it: when the pane was left, the connection dropped or the fence went
    /// up meanwhile, the action is dropped, from a key too. `left` is told as the request leaves.
    public func perform(action: String, args: JSONObject?, origin: ActionOrigin = .key, title: String? = nil,
                        first: (@MainActor () async -> Void)? = nil,
                        left: (@MainActor () -> Void)? = nil,
                        ended: (@MainActor (Bool) -> Void)? = nil,
                        then: @escaping @MainActor ([JSONObject]) -> Void) {
        let palette = origin == .palette, title = palette ? title : nil
        guard isCurrent, !palette || link.isConnected else {
            if !isOver, live || fence.isUp { noteFenceDrop() } else { onActionFailed?(.actionNotSent(action: action, title: title)) }
            ended?(false)
            return
        }
        var p: JSONObject = ["action": action, "origin": origin.rawValue, "session_id": sessionID, "block_id": blockID]
        if let args, !args.isEmpty { p["args"] = args }
        var work = Work(method: "client.action", payload: p, action: action, title: title, fromPalette: palette)
        work.first = first
        work.leaves = {
            left?()
            return true
        }
        work.then = { then($0.arr("client_actions")) }
        work.ended = ended
        enqueue(work)
    }

    /// Sends a key to the server's Lua key bindings (`client.key`); unhandled, it reaches this pane.
    public func forward(key: JSONObject) {
        guard isCurrent else {
            if !isOver { noteFenceDrop() }
            return
        }
        enqueue(Work(method: "client.key", payload: ["session_id": sessionID, "block_id": blockID, "key": key]))
    }

    // MARK: Ownership

    public func release() async {
        _ = try? await link.call("session.disown_block", ["session_id": sessionID, "block_ids": [blockID]])
    }
}

/// What typed input was meant for: the screen and the connection of one moment
/// (`TerminalStream.inputStamp`). Compared before the input is written: with another stamp it
/// would reach a program state the user did not see.
public struct InputStamp: Equatable, Sendable {
    /// How many fences went up.
    var raises: Int
    /// The fence was up, whether it showed or not.
    var fenced: Bool
    /// How often the control connection connected, and whether it was up.
    var connection: Int
    public internal(set) var connected: Bool
    /// Moves when the stream stops, parks or changes sessions.
    var input: Int
    /// How often input was lost, or arrived in part: a piece of it may stand in the program's line.
    var losses: Int

    /// The same moment but for the fence, which may have come down since: it judged what it held.
    public func isSameBehindFence(as other: InputStamp) -> Bool {
        var other = other
        other.fenced = fenced
        return self == other
    }

    /// Input was lost, or arrived in part, since `other`: whoever lost it told the user.
    public func lostInput(since other: InputStamp) -> Bool { losses != other.losses }
}
