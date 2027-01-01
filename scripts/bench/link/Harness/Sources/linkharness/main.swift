// linkharness <address> <scenario> <pane>[,<pane>] : one run of one scenario against a server, in the
// order the app makes its calls (`ServerConnection.bootstrap`, `TerminalStream`). Prints one JSON
// object: `marks`, epoch milliseconds, and `error`. Panes are named by the content of server.mjs:
// shell, plain, colour, alternate.
//
//   launch  connect, sync, open the pane when the tabs are in, read everything else
//   switch  launch on `shell`, wait for quiet, then open the pane, never opened before
//   parked  launch on the pane, park it, wait, come back to it
//   key     launch on `shell`; one key as soon as keys go, while the sync runs, then ten at rest
//   cut     launch on `shell`; so many long panes, `2` or `2-plain`, load unseen, and a key ends that in its own turn
//   beside  the same, but the loads go on beside the key
//   fault   something happens to the link and letters are typed: Faults.swift
//
// LINK_TRY=creators,panes : what an order costs. `creators` asks for `block_creator.list`, `panes` for
// every pane's title, status and process, only once the open pane has its screen. Not what the app does.
//
// It differs from the app: nothing is drawn (READY counts when its bytes were read), no fit claim,
// `client.keymap` is asked without the app's list of actions, and there is one computer.
import Foundation
import RexKit

func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }

@MainActor final class Sink: TerminalSink {
    var began: Double?, ready: Double?, end: Double?, fenceDown: Double?, bytes = 0, readyBytes = 0
    var onOutput: ((String) -> Void)?
    var onReady: (() -> Void)?
    var onFenceUp: (() -> Void)?
    /// When a whole screen came, each time.
    var readies: [Double] = []
    /// Each time the fence went up or came down.
    var fences: [(at: Double, up: Bool)] = []
    /// Whether the screen that came is the one shown before: what the app asks its terminal.
    var showsSame: () -> Bool = { true }
    var lastByte = 0.0
    var fenceWaiter: CheckedContinuation<Void, Never>?
    func streamReset(cols: Int, rows: Int) {}
    func streamSnapshot(_ text: String) {}
    func streamGhosttySnapshot(_ part: GhosttySnapshotPart) -> Bool {
        switch part {
        case .begin: began = nowMs(); ready = nil; end = nil; bytes = 0
        case .bytes(let b): bytes += b.count
        case .ready: ready = nowMs(); readyBytes = bytes; lastByte = nowMs(); readies.append(lastByte); onReady?()
        case .end: end = nowMs()
        }
        return true
    }
    func streamFeed(_ b: UnsafeBufferPointer<UInt8>) {
        lastByte = nowMs()
        // A character cut in two by a message's end waits for its rest.
        let bytes = cut + b, lead = bytes.suffix(3).lastIndex { $0 >= 0xC0 }
        let whole = lead.map { bytes.count - $0 < (bytes[$0] >= 0xF0 ? 4 : bytes[$0] >= 0xE0 ? 3 : 2) ? $0 : bytes.count } ?? bytes.count
        cut = Array(bytes[whole...])
        onOutput?(String(decoding: bytes[..<whole], as: UTF8.self))
    }
    private var cut: [UInt8] = []
    func streamResized(cols: Int, rows: Int, owner: String?) {}
    func streamTheme(_ theme: JSONObject) {}
    func streamExited(code: Int?) {}
    func streamStatus(_ status: TerminalStream.Status) {}
    func streamFence(_ up: Bool, screen: Bool) {
        fences.append((nowMs(), up))
        if up { fenceDown = nil; onFenceUp?(); return }
        fenceDown = nowMs()
        fenceWaiter?.resume(); fenceWaiter = nil
    }
    func streamShowsScreenItHeld() -> Bool { showsSame() }
    /// Waits until typing goes.
    func current() async {
        if fenceDown != nil { return }
        await withCheckedContinuation { fenceWaiter = $0 }
    }
}

struct Pane: Sendable { var session: String, block: String, kind: String, window: String }

@MainActor final class Run {
    let control: RexControl
    var marks: [String: Double] = [:]
    var panes: [Pane] = []
    var creators: Task<Void, Never>?
    var rest: Task<Void, Never>?
    var streams: [TerminalStream] = []

    init(_ address: String) {
        control = RexControl(address: address, client: ClientInfo(name: "linkharness", version: "1", label: "linkharness"))
    }
    func mark(_ name: String) { if marks[name] == nil { marks[name] = nowMs() } }

    /// `ServerConnection.start` and the first sync.
    func launch(shown: String?) async throws {
        mark("start")
        try await control.connect()
        mark("welcome")
        try await sync()
    }

    /// `ServerConnection.bootstrap`, up to the tabs; `rest` goes on with the metadata.
    func sync() async throws {
        let r = try await control.call("session.bootstrap", ["event_scope": "all", "attach_session_ids": [String]()])
        mark("bootstrap")
        // Once per server process, not on every sync.
        if creators == nil { creators = Task { if later("creators") { await screen() }; _ = try? await control.call("block_creator.list"); mark("creators") } }
        let ids = (r.obj("attach_all")?.arr("sessions") ?? []).compactMap { $0.str("session_id") }
        var views: [String: SessionView] = [:]
        await withTaskGroup(of: SessionView?.self) { g in
            for id in ids { g.addTask { await self.view(id) } }
            for await v in g { if let v { views[v.sessionID] = v } }
        }
        mark("tabs")
        if panes.isEmpty { for id in ids {
            for w in views[id]?.windows ?? [] {
                let kinds = w.label.split(separator: "-").dropLast()
                for (b, kind) in zip(w.allBlocks, kinds) { panes.append(Pane(session: id, block: b.id, kind: String(kind), window: w.id)) }
            }
        } }
        rest = Task {
            if later("panes") { await screen() }
            await withTaskGroup(of: Void.self) { g in
                for p in panes { for m in ["program_status", "title", "process"] { g.addTask { await self.read(p, m) } } }
            }
            mark("panes")
            _ = try? await control.call("hosts.list")
            _ = try? await control.call("server.version")
            _ = try? await control.call("server.whoami")
            _ = try? await control.call("client.keymap", ["server_actions": "configured"])
            await creators?.value
            mark("metadata")
        }
    }

    let tries = Set((ProcessInfo.processInfo.environment["LINK_TRY"] ?? "").split(separator: ",").map(String.init))
    func later(_ what: String) -> Bool { tries.contains(what) }
    /// Waits until the first pane opened has its screen.
    func screen() async { while keep.first?.ready == nil { try? await Task.sleep(for: .milliseconds(5)) } }

    func view(_ id: String) async -> SessionView? {
        guard let r = try? await control.call("session.attach", ["session_id": id]), let v = r.obj("view") else { return nil }
        return SessionView(v)
    }
    func read(_ p: Pane, _ method: String) async {
        _ = try? await control.blockCall("com.superlogical.terminal.\(method)", session: p.session, block: p.block)
    }

    func open(_ kind: String) -> (TerminalStream, Sink) {
        // Not one that is open: a client has one stream for each pane.
        guard let p = panes.first(where: { $0.kind == kind && !opened.contains($0.block) }) else { fatalError("no pane \(kind)") }
        opened.insert(p.block)
        let s = TerminalStream(control: control, sessionID: p.session, blockID: p.block)
        let sink = Sink()
        s.sink = sink
        streams.append(s)
        keep.append(sink)
        return (s, sink)
    }
    var keep: [Sink] = []
    var opened: Set<String> = []

    func take(_ sink: Sink, _ prefix: String) {
        marks[prefix + "begin"] = sink.began; marks[prefix + "ready"] = sink.ready
        marks[prefix + "end"] = sink.end; marks[prefix + "typing"] = sink.fenceDown
        marks[prefix + "bytes"] = Double(sink.bytes); marks[prefix + "readyBytes"] = Double(sink.readyBytes)
    }

    /// One letter to the first output with it, then a Control-U.
    func key(_ s: TerminalStream, _ sink: Sink, _ letter: String) async -> Double {
        let from = nowMs()
        let ms = await withCheckedContinuation { (c: CheckedContinuation<Double, Never>) in
            sink.onOutput = { text in
                guard text.contains(letter) else { return }
                sink.onOutput = nil
                c.resume(returning: nowMs() - from)
            }
            s.send(text: letter)
        }
        s.send([0x15])
        return ms
    }

    func scenario(_ name: String, _ kind: String) async throws {
        switch name {
        case "cut", "beside":
            try await launch(shown: nil)
            let (s, sink) = open("shell"); s.start()
            await sink.current(); await rest?.value
            try await Task.sleep(for: .seconds(1))
            var idle: [Double] = []
            for l in ["a", "b", "c", "d", "e"] { idle.append(await key(s, sink, l)); try await Task.sleep(for: .milliseconds(700)) }
            marks["keyIdle"] = idle.sorted()[2]
            let what = kind.split(separator: "-"), plain = what.count > 1
            let loads = (0..<Int(what[0])!).map { _ in open(plain ? "plain" : "colour") }
            for (l, _) in loads { l.startUnseen() }
            // A plain one is over in less than that.
            if plain { while loads.allSatisfy({ $0.1.bytes == 0 }) { try await Task.sleep(for: .milliseconds(1)) } } else { try await Task.sleep(for: .seconds(2)) }
            marks["loading"] = Double(loads.count { $0.1.end == nil })
            if name == "cut" { for (l, _) in loads { l.park(); l.stop() } }
            marks["keyCut"] = await key(s, sink, "q")
            marks["keyCut2"] = await key(s, sink, "r")
            marks["keyCut3"] = await key(s, sink, "t")
        case "launch":
            try await launch(shown: nil)
            let (s, sink) = open(kind)
            mark("asked"); s.start()
            await sink.current()
            take(sink, "")
            await rest?.value
        case "switch":
            try await launch(shown: nil)
            let (a, first) = open("shell"); a.start()
            await first.current(); await rest?.value
            try await Task.sleep(for: .seconds(1))
            let (s, sink) = open(kind)
            mark("asked"); s.start()
            await sink.current()
            take(sink, "")
        case "parked":
            try await launch(shown: nil)
            let (s, sink) = open(kind); s.start()
            await sink.current(); await rest?.value
            s.park()
            try await Task.sleep(for: .seconds(3))
            sink.fenceDown = nil
            mark("asked"); s.unpark()
            await sink.current()
            marks["typing"] = sink.fenceDown
        case "key":
            try await launch(shown: nil)
            let (s, sink) = open("shell"); s.start()
            await sink.current(); take(sink, "")
            marks["keySync"] = await key(s, sink, "q")
            mark("keySyncOver")
            await rest?.value
            try await Task.sleep(for: .seconds(1))
            var idle: [Double] = []
            for l in ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"] {
                idle.append(await key(s, sink, l)); try await Task.sleep(for: .milliseconds(700))
            }
            marks["keyIdle"] = idle.sorted()[5]
        default: fatalError("no scenario \(name)")
        }
    }
}

let args = CommandLine.arguments
guard args.count >= (args.dropFirst(2).first == "fault" ? 8 : 4) else { print("usage: linkharness <address> launch|switch|parked|key <pane>, cut|beside <loads>[-plain], or fault <pane> …: Faults.swift"); exit(2) }
Task { @MainActor in
    let run = Run(args[1])
    var out: [String: Any] = [:]
    let limit = Task { try await Task.sleep(for: .seconds(900)); print("{\"error\":\"no end after 900 s\"}"); exit(1) }
    do {
        if args[2] == "fault" { out = try await run.fault(args[3], args[4], Set(args[5].split(separator: ",").map(String.init)), limit: Double(args[6])!, log: args[7]) }
        else { try await run.scenario(args[2], args[3]) }
    } catch { out["error"] = "\(error)" }
    limit.cancel()
    for s in run.streams { s.stop() }
    run.control.disconnect()
    try? await Task.sleep(for: .milliseconds(300))
    out["marks"] = run.marks
    print(String(decoding: try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]), as: UTF8.self))
    exit(0)
}
RunLoop.main.run()
