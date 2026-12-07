import XCTest
@_spi(Sample) @testable import RexKit

/// A test's view of the sample: its connections, the events each got, and the streams it
/// opened. `close()` ends them all and checks that no timer of the sample is left.
@MainActor
final class SampleHarness {
    let sample: SampleRex
    private(set) var controls: [RexControl] = []
    private(set) var streams: [TerminalStream] = []
    /// Every event, by connection, as `RexControl.onEvent` gave it.
    private(set) var events: [[(seq: Int, event: JSONObject)]] = []
    private(set) var trace: [String] = []

    init(timeScale: Double = 0.05) {
        sample = SampleRex(timeScale: timeScale)
        sample.world.trace = { [weak self] in self?.trace.append($0) }
    }

    var world: SampleWorld { sample.world }

    /// A connected client that has called `session.bootstrap` (unless `bootstrap` is false).
    func connect(bootstrap: Bool = true) async throws -> RexControl {
        let c = RexControl(sample: sample, client: ClientInfo(name: "test", version: "0", label: "test"))
        let index = events.count
        events.append([])
        c.onEvent = { [weak self] seq, e in self?.events[index].append((seq, e)) }
        controls.append(c)
        try await c.connect()
        if bootstrap { try await c.call("session.bootstrap", ["attach_all": true]) }
        return c
    }

    func tab(_ session: String, _ tab: String) throws -> SampleRex.Tab {
        try XCTUnwrap(sample.find(session: session, tab: tab))
    }

    /// A live stream of `block` on `control`, with its session attached first.
    func stream(_ control: RexControl, _ tab: SampleRex.Tab, block: Int = 0) async throws -> (TerminalStream, RecordingSink) {
        try await control.call("session.attach", ["session_id": tab.sessionID])
        let sink = RecordingSink()
        let s = TerminalStream(control: control, sessionID: tab.sessionID, blockID: tab.blockIDs[block])
        s.sink = sink
        streams.append(s)
        s.start()
        return (s, sink)
    }

    /// The type of each event of connection `i`, a session's own events by their inner type.
    func types(_ i: Int = 0) -> [String] {
        events[i].map { SampleHarness.type(of: $0.event) }
    }

    static func type(of e: JSONObject) -> String {
        e.str("type") == "session_event" ? e.obj("payload")?.obj("event")?.str("type") ?? "" : e.str("type") ?? ""
    }

    /// The inner payloads of every `block_event` named `name`, for `block`.
    func blockEvents(_ name: String, block: String, _ i: Int = 0) -> [JSONObject] {
        events[i].compactMap { e -> JSONObject? in
            guard let ev = e.event.obj("payload")?.obj("event"), ev.str("type") == "block_event",
                  let p = ev.obj("payload"), p.str("block_id") == block, p.str("name") == name else { return nil }
            return p.obj("payload")
        }
    }

    func close() async {
        for s in streams { s.stop() }
        for c in controls { c.disconnect() }
        streams = []
        controls = []
        _ = await eventually { sample.isIdle }
        sample.stopAll()
        XCTAssertTrue(sample.isIdle, "a timer of the sample outlived its streams")
    }
}

/// A terminal sink that keeps what it was given.
@MainActor
final class RecordingSink: TerminalSink {
    var fence: [Bool] = []
    var snapshots: [String] = []
    var fed: [UInt8] = []
    var resizes: [(cols: Int, rows: Int, owner: String?)] = []
    var statuses: [TerminalStream.Status] = []

    var fedText: String { String(decoding: fed, as: UTF8.self) }
    /// What the pane shows, roughly: the last screen read and everything fed after it.
    var shown: String { (snapshots.last ?? "") + fedText }
    var isCurrent: Bool { fence.last == false && !snapshots.isEmpty }

    func streamReset(cols: Int, rows: Int) { fed = [] }
    func streamSnapshot(_ text: String) { snapshots.append(text) }
    func streamGhosttySnapshot(_ part: GhosttySnapshotPart) -> Bool { true }
    func streamFeed(_ bytes: UnsafeBufferPointer<UInt8>) { fed.append(contentsOf: bytes) }
    func streamResized(cols: Int, rows: Int, owner: String?) { resizes.append((cols, rows, owner)) }
    func streamTheme(_ theme: JSONObject) {}
    func streamExited(code: Int?) {}
    func streamStatus(_ status: TerminalStream.Status) { statuses.append(status) }
    func streamFence(_ up: Bool, screen: Bool) { fence.append(up) }
}
