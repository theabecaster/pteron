// linkharness <address> fault <pane> <moment> <options> <limit, s> <the pane's log>
//
// A launch, one pane, and something that run.mjs does to the link, to the program or to neither, at a
// moment of this run's. Then somebody types until typing goes again: five letters in a row show in the live output
// (ten with `type`).
//
//   launch   from the start of the launch on
//   half     in the middle of the pane's history: run.mjs sees that in the proxy and says so
//   rest     a second after everything is there; this says `@rest` and waits for run.mjs
//   away     the same, and the app goes to the background; this says `@away`, and run.mjs's word is the return
//
// Options: `panes` opens two more panes at once. `type` types a letter every 200 ms, from two seconds
// before the event; without it the next letter comes when the last one shows, is known to be lost, or after
// 5 s of nothing. `each300` types a letter every 300 ms from the event on, for 40 s, whatever becomes of them (any
// number of milliseconds): without it a build that holds a letter gets another typing than one that loses it, so only
// with it are two builds' lost letters to be compared. `return` presses Return once, half a second after the event (0.2 s after a return to the
// front), then goes on with letters. `cellular`: the path is an expensive one. `route`: iOS reports another
// path with the event.
//
// Every letter is another character, so that the program's log (recorder.mjs) tells which one arrived, and
// how often. The sync after each connection and the calls at a return are the app's.
import Foundation
import RexKit

/// What the program in the pane wrote down.
struct PaneLog {
    var got: [String: Double] = [:], question: Double?, lastWrite = 0.0
    init(_ path: String) {
        for line in (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n") ?? [] {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let t = o["t"] as? Double else { continue }
            lastWrite = t
            for c in o["got"] as? String ?? "" { got[String(c)] = got[String(c)] ?? t }
            if o["wrote"] as? String == "question" { question = t }
        }
    }
}

/// run.mjs's word, with the time it acted.
@MainActor final class Go {
    private var at: Double?
    init() {
        FileHandle.standardInput.readabilityHandler = { h in
            let text = String(decoding: h.availableData, as: UTF8.self)
            guard let t = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { h.readabilityHandler = nil; return }
            Task { @MainActor in self.at = t }
        }
    }
    func wait() async -> Double { while at == nil { await pause(5) }; return at! }
}

func pause(_ ms: Double) async { try? await Task.sleep(for: .milliseconds(max(0, ms))) }

/// Types, and knows what became of each letter as far as the phone can tell.
@MainActor final class Typist {
    /// `echoed`: it showed in the live output, not only in a screen that came whole, over which nobody can type yet.
    struct Key { var text: String, typed: Double, shown: Double?, echoed = false }
    let stream: TerminalStream, sink: Sink, log: String
    var keys: [Key] = [], notices: [[Any]] = [], lost = false, sawQuestion: Double?

    init(_ stream: TerminalStream, _ sink: Sink, log: String) {
        (self.stream, self.sink, self.log) = (stream, sink, log)
        let told: (String) -> Void = { [unowned self] in notices.append([nowMs(), $0]); lost = true }
        stream.onFenceNotice = { told("\($0)") }
        stream.onActionFailed = { told("\($0)") }
        stream.onInputDropped = { [unowned self] in lost = true }
        sink.onOutput = { [unowned self] text in
            let now = nowMs()
            for i in keys.indices where keys[i].shown == nil && keys[i].text != "\r" && text.contains(keys[i].text) { keys[i].shown = now; keys[i].echoed = true }
            if text.contains("Question") { sawQuestion = sawQuestion ?? now }
        }
        // A screen that came whole shows what the program had got before it.
        sink.onReady = { [unowned self] in
            let now = nowMs(), pane = PaneLog(log), from = sink.began ?? now
            for i in keys.indices where keys[i].shown == nil && pane.got[keys[i].text] ?? .infinity < from { keys[i].shown = now }
            if pane.question ?? .infinity < from { sawQuestion = sawQuestion ?? now }
        }
        // The same screen, if the program wrote nothing since the last byte that was on show as the fence went up.
        var shownUntil = 0.0
        sink.onFenceUp = { [unowned sink] in shownUntil = sink.lastByte }
        sink.showsSame = { PaneLog(log).lastWrite <= shownUntil }
    }
    func press(_ text: String) { keys.append(Key(text: text, typed: nowMs(), shown: nil)); stream.send(text: text) }
    func letter() { lost = false; press(String(UnicodeScalar(UInt32(0x4E00 + keys.count))!)) }
    /// Typing goes: `count` letters in a row, typed since `event`, showed.
    func goes(since event: Double, _ count: Int) -> Bool {
        var row = 0
        for k in keys where k.typed >= event && k.text != "\r" { row = k.echoed ? row + 1 : 0; if row == count { return true } }
        return false
    }
}

extension Run {
    func fault(_ kind: String, _ moment: String, _ options: Set<String>, limit: Double, log: String) async throws -> [String: Any] {
        let go = Go()
        if options.contains("cellular") { control.pathChanged(satisfied: true, expensive: true, interfaceChanged: false) }
        var connections = 0, notes: [[Any]] = []
        control.onNote = { notes.append([nowMs(), "\($0.kind)", $0.code]) }
        control.observeConnected { [unowned self] in
            connections += 1
            Task { try? await self.sync() }
            return true
        }
        mark("start")
        if moment == "launch" { mark("event") }
        // Fails with the first attempt; the control connection goes on trying by itself.
        Task { try? await control.connect() }
        try await until(limit) { !self.panes.isEmpty }
        let (stream, sink) = open(kind), typist = Typist(stream, sink, log: log)
        mark("asked"); stream.start()
        let others = options.contains("panes") ? ["plain", "shell"].map { open($0) } : []
        for o in others { o.0.start() }

        var over = false
        func typeOn() { Task { while !over { typist.letter(); await pause(200) } } }
        switch moment {
        case "launch": break
        case "half": marks["event"] = await go.wait()
        default:
            try await until(limit) { self.keep.allSatisfy { $0.fenceDown != nil } }
            marks["typing"] = nowMs()
            await rest?.value
            await pause(1000)
            if options.contains("type") { typeOn(); await pause(2000) }
            if moment == "away" {
                for s in streams { s.leftFront() }
                control.enteredBackground()
                print("@away"); fflush(stdout)
                _ = await go.wait()
                mark("event")
                let before = connections
                if control.state == .connected {
                    control.observeVerdict { [unowned self] in if before == connections { Task { try? await self.sync() } }; return false }
                }
                control.wake()
                for s in streams { s.wake() }
            } else {
                print("@rest"); fflush(stdout)
                marks["event"] = await go.wait()
                if options.contains("route") { control.pathChanged(satisfied: true, expensive: true, interfaceChanged: true) }
            }
        }
        let event = marks["event"]!, end = event + limit * 1000
        if options.contains("return") {
            await pause(event + (moment == "away" ? 200 : 500) - nowMs())
            mark("return")
            typist.press("\r")
            await pause(event + 2000 - nowMs())
        }
        if let each = options.compactMap({ $0.hasPrefix("each") ? Double($0.dropFirst(4)) : nil }).first {
            for i in 0..<Int(40_000 / each) {
                await pause(event + Double(i) * each - nowMs())
                typist.letter()
            }
        } else if options.contains("type") {
            if moment == "half" || moment == "launch" { typeOn() }
            while !typist.goes(since: event, 10), nowMs() < end { await pause(10) }
            over = true
        } else {
            while !typist.goes(since: event, 5), nowMs() < end {
                typist.letter()
                let asked = nowMs()
                while typist.keys.last!.shown == nil, !typist.lost, nowMs() - asked < 5000, nowMs() < end { await pause(5) }
                await pause(typist.keys.last!.shown == nil ? 300 : asked + 500 - nowMs())
            }
        }
        // What comes late comes now.
        await pause(3000)
        mark("over")
        marks["saw"] = typist.sawQuestion
        return ["keys": typist.keys.map { [$0.text, $0.typed, $0.shown ?? 0, $0.echoed] as [Any] }, "notices": typist.notices, "notes": notes,
                "fences": keep.map { $0.fences.map { [$0.at, $0.up] as [Any] } }, "screens": keep.map(\.readies), "connections": connections]
    }

    private func until(_ limit: Double, _ done: () -> Bool) async throws {
        let from = nowMs()
        while !done() {
            guard nowMs() - from < limit * 1000 else { throw RexError(code: "late", message: "the moment never came") }
            await pause(5)
        }
    }
}
