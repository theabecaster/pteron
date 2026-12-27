import Foundation
import Observation
import RexKit
import SwiftUI
import Testing
@testable import Pteron

/// Which finished agents are new to the person: where a computer's dots begin, what counts as
/// having looked, and what is kept for the next launch.
@MainActor
@Suite(.serialized) struct SeenResultsTests {
    /// The app with one computer, whose tab w1 holds b1 and b2 and whose tab w2 holds b3, and a
    /// clock and panes the test moves by hand.
    @MainActor
    final class Rig {
        let model: AppModel
        let server: ServerConnection
        let results: SeenResults
        /// Panes whose screen is out of date, and who waits for each.
        var fenced: Set<String> = []
        private var waiters: [(String, @MainActor () -> Void)] = []
        var fences: [String: Int] = [:]
        /// Panes less than half on screen.
        var aside: Set<String> = []
        let clock = Clock()
        var inView: Set<ScreenAwake.Pane> = []

        init(store: SeenResultsStore? = nil, results states: [String: (String, String)] = [:], unread: Set<String> = []) throws {
            let suite = "seen-results-\(UUID().uuidString)"
            let d = try #require(UserDefaults(suiteName: suite))
            d.removePersistentDomain(forName: suite)
            model = AppModel(prefs: Prefs(defaults: d), connect: false)
            server = ServerConnection(config: ServerConfig(id: Self.id, name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: model.prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
            results = SeenResults(store: store, sleep: { [clock] _ in await clock.sleep() })
            results.servers = { [server] in [server] }
            results.screen = .init(
                whenCurrent: { [weak self] pane, body in
                    guard let self else { return }
                    if self.fenced.contains(pane.block) { self.waiters.append((pane.block, body)) } else { body() }
                },
                current: { [weak self] pane in
                    guard let self, !self.fenced.contains(pane.block) else { return nil }
                    return self.fences[pane.block, default: 0]
                },
                holds: { [weak self] look in
                    guard let self, !self.aside.contains(look.pane.block) else { return false }
                    return self.server.currentMeta(look.pane.block)?.result == look.result
                        && self.results.due(in: self.inView, on: [self.server]).contains(look)
                })
            server.agentsKnown = { [weak self] in if let self { self.results.read(self.server) } }
            server.resultRepeated = { [weak self] in
                self?.results.repeated(.init(server: Self.id, block: $0), shown: $1, newest: $2)
            }
            server.sessions = [SessionEntry(id: "s1", label: "s1")]
            show(["b1", "b2", "b3"])
            for (block, r) in states { set(block, r.0, r.1) }
            server.phase = .online
            server.synced = true
            for b in unread { server.statusesNotApplied("s1", b, failed: true) }
            server.agentsWereRead()
        }

        static let id = UUID(uuidString: "00000000-0000-0000-0000-0000000000d1")!

        func show(_ blocks: [String]) {
            let windows = [("w1", ["b1", "b2"]), ("w2", ["b3"])].map { w, held -> JSONObject in
                ["window_id": w, "layers": [["kind": "tiled", "blocks": held.filter(blocks.contains).map {
                    ["block_id": $0, "creator_name": "com.superlogical.terminal"] as JSONObject
                }] as JSONObject]]
            }
            server.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "active_window_id": "w1", "windows": windows])]
        }

        /// The pane's agent as a read finds it.
        func set(_ block: String, _ state: String, _ at: String, words: String = "All tests pass") {
            var m = BlockMeta()
            m.statuses = ["": ProgramStatus(["state": state, "app": "claude", "msg": words, "updated_at": at])]
            server.meta[block] = m
        }

        /// The same as the server tells it.
        func hear(_ block: String, _ state: String, _ at: String) {
            server.handleBlockEvent(sessionID: "s1", [
                "block_id": block, "name": "program_status_changed",
                "payload": ["id": "", "record": ["state": state, "app": "claude", "msg": "All tests pass",
                                                 "updated_at": at] as JSONObject] as JSONObject])
            server.applyPendingMeta()
        }

        /// The panes whose rows show a dot.
        func dots() async -> [String] {
            for _ in 0..<5 { await Task.yield() }
            return server.agentKeys.filter { results.isNew($0, on: server) }.map(\.blockID)
        }

        /// What `ResultLooker` does when anything it reads changes.
        func look(at blocks: Set<String>) async {
            for _ in 0..<5 { await Task.yield() }
            inView = Set(blocks.map { .init(server: server.id, block: $0) })
            results.look(inView, due: results.due(in: inView, on: [server]))
            for _ in 0..<5 { await Task.yield() }
        }

        /// The second is up for every look under way.
        func second() async {
            clock.wake()
            for _ in 0..<10 { await Task.yield() }
        }

        func fence(_ block: String, up: Bool) async {
            if up {
                fenced.insert(block)
                fences[block, default: 0] += 1
            } else {
                fenced.remove(block)
                let ready = waiters.filter { $0.0 == block }
                waiters.removeAll { $0.0 == block }
                for r in ready { r.1() }
            }
            for _ in 0..<5 { await Task.yield() }
        }
    }

    @MainActor
    final class Clock {
        private(set) var sleeping: [CheckedContinuation<Void, Never>] = []
        func sleep() async { await withCheckedContinuation { sleeping.append($0) } }
        func wake() {
            let due = sleeping
            sleeping = []
            for s in due { s.resume() }
        }
    }

    // MARK: Where the dots begin

    @Test func whatWasThereWhenTheComputerWasFirstReadIsNoNews() async throws {
        let rig = try Rig(results: ["b1": ("done", "1"), "b3": ("error", "1")])
        #expect(await rig.dots() == [])
        rig.set("b2", "working", "2")
        rig.set("b3", "error", "2")
        #expect(await rig.dots() == ["b3"], "it failed again")
        rig.set("b2", "done", "3")
        #expect(await rig.dots() == ["b2", "b3"])
        // It works again, for whoever sits at the desk: the dot goes by itself.
        rig.set("b2", "working", "4")
        #expect(await rig.dots() == ["b3"])
        rig.set("b2", "blocked", "5")
        #expect(await rig.dots() == ["b3"], "a waiting agent has its own sign")
    }

    @Test func aServerThatSaysNoTimeShowsNoDot() async throws {
        let rig = try Rig()
        rig.set("b1", "done", "")
        #expect(await rig.dots() == [])
        #expect(rig.server.agentKeys.first?.state == "done")
    }

    /// The first read of a pane may fail. What it held isn't known then, so its dots begin when it
    /// is read at last, also when that read finds no result.
    @Test func aPaneThatCouldNotBeReadBeginsAtItsOwnFirstRead() async throws {
        let rig = try Rig(results: ["b1": ("done", "old")], unread: ["b1", "b2"])
        #expect(await rig.dots() == [])
        #expect(rig.results.computers[Rig.id]?.pending == ["b1", "b2"])

        // b1's read finds an old result, b2's finds an agent at work: the same keys as before.
        rig.set("b1", "done", "1")
        rig.server.statusesApplied("b1")
        #expect(await rig.dots() == [])
        rig.server.statusesApplied("b2")
        #expect(await rig.dots() == [])
        #expect(rig.results.computers[Rig.id]?.pending == [])

        rig.set("b1", "done", "2")
        rig.set("b2", "done", "2")
        #expect(await rig.dots() == ["b1", "b2"])
    }

    @Test func aPaneNotReadOnThisConnectionShowsNoDotAndIsNotCleared() async throws {
        let rig = try Rig()
        rig.set("b1", "done", "1")
        #expect(await rig.dots() == ["b1"])
        // Connected again, and its read failed: what the row says may be old.
        rig.server.synced = false
        #expect(await rig.dots() == [])
        rig.server.agentsWentStale()
        rig.server.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        #expect(await rig.dots() == [], "none without a connection")
        rig.server.phase = .online
        rig.server.synced = true
        #expect(await rig.dots() == ["b1"])
    }

    // MARK: The same result

    @Test func aResultSaidAgainStaysSeenAlsoAfterTheNextRead() async throws {
        let rig = try Rig()
        rig.hear("b1", "working", "0")
        rig.hear("b1", "done", "1")
        await rig.look(at: ["b1"])
        await rig.second()
        await rig.look(at: [])
        #expect(await rig.dots() == [])

        let drawn = Drawn()
        withObservationTracking { _ = rig.server.agentKeys.map { rig.results.isNew($0, on: rig.server) } } onChange: { drawn.bump() }
        for at in 2...9 { rig.hear("b1", "done", "\(at)") }
        #expect(await rig.dots() == [])
        #expect(drawn.count == 0, "no list draws for a report that says the same")

        // A read after a reconnect knows only the newest time.
        rig.server.agentsWentStale()
        rig.set("b1", "done", "9")
        rig.server.agentsWereRead()
        #expect(await rig.dots() == [])

        // The same words after more work are news.
        rig.hear("b1", "working", "10")
        rig.hear("b1", "done", "11")
        #expect(await rig.dots() == ["b1"])
    }

    @Test func aRepeatOfAResultNobodySawIsStillOneDot() async throws {
        let rig = try Rig()
        rig.hear("b1", "done", "1")
        rig.hear("b1", "done", "2")
        #expect(await rig.dots() == ["b1"])
        await rig.look(at: ["b1"])
        await rig.second()
        await rig.look(at: [])
        rig.set("b1", "done", "2")
        #expect(await rig.dots() == [], "the read brings the newer time")
    }

    @Test func aPaneOfTwoProgramsShowsNeitherResultTwice() {
        var known = ComputerResults()
        let a = ResultRef(record: "a", at: "1"), b = ResultRef(record: "b", at: "2")
        ResultRules.see([a], block: "p", in: &known)
        ResultRules.see([b], block: "p", in: &known)
        #expect(!ResultRules.isNew(a, block: "p", in: known) && !ResultRules.isNew(b, block: "p", in: known))
        for i in 0..<50 { ResultRules.see([ResultRef(record: "a", at: "x\(i)")], block: "p", in: &known) }
        #expect(known.seen["p"]?.count == ResultRules.kept)
        #expect(!ResultRules.isNew(a, block: "p", in: ComputerResults(seen: ["p": [a]])))
        #expect(!ResultRules.isNew(a, block: "p", in: nil), "a computer not read yet")
    }

    // MARK: Looking

    @Test func aSecondInViewClearsTheDotAndAGlanceDoesNot() async throws {
        let rig = try Rig()
        rig.set("b1", "done", "1")
        rig.set("b2", "done", "1")
        rig.set("b3", "done", "1")
        #expect(await rig.dots() == ["b1", "b2", "b3"])
        await rig.look(at: ["b1", "b2"])
        #expect(await rig.dots() == ["b3"], "a pane in view shows none meanwhile")

        // Covered, or left, before the second is up: not seen.
        await rig.look(at: ["b2"])
        await rig.second()
        await rig.look(at: [])
        #expect(await rig.dots() == ["b1", "b3"])

        // Back for a new second: the old one doesn't count.
        await rig.look(at: ["b1"])
        #expect(rig.clock.sleeping.count == 1)
        await rig.look(at: [])
        await rig.look(at: ["b1"])
        await rig.look(at: [])
        await rig.second()
        #expect(await rig.dots() == ["b1", "b3"])
    }

    @Test func theSecondStartsWhenThePaneShowsItsCurrentScreen() async throws {
        let rig = try Rig()
        rig.set("b1", "done", "1")
        // A slow first connection.
        await rig.fence("b1", up: true)
        await rig.look(at: ["b1"])
        #expect(rig.clock.sleeping.isEmpty)
        await rig.fence("b1", up: false)
        #expect(rig.clock.sleeping.count == 1)
        // The screen fell behind and caught up within the second: it starts over.
        await rig.fence("b1", up: true)
        await rig.fence("b1", up: false)
        await rig.second()
        #expect(rig.results.computers[Rig.id]?.seen["b1"] == nil)
        #expect(rig.clock.sleeping.count == 1)
        // Behind when the second is up: it waits again.
        await rig.fence("b1", up: true)
        await rig.second()
        #expect(rig.clock.sleeping.isEmpty)
        await rig.fence("b1", up: false)
        await rig.second()
        #expect(rig.results.computers[Rig.id]?.seen["b1"]?.map(\.at) == ["1"])
    }

    @Test func aPaneMostlyOffScreenIsNotSeen() async throws {
        let rig = try Rig()
        rig.set("b1", "done", "1")
        rig.aside = ["b1"]
        await rig.look(at: ["b1"])
        await rig.second()
        #expect(rig.results.computers[Rig.id]?.seen["b1"] == nil)
        rig.aside = []
        await rig.second()
        #expect(rig.results.computers[Rig.id]?.seen["b1"]?.map(\.at) == ["1"])
    }

    @Test func aResultReplacedDuringTheSecondIsNotSeen() async throws {
        let rig = try Rig()
        rig.set("b1", "done", "1")
        await rig.look(at: ["b1"])
        rig.set("b1", "done", "2")
        await rig.second()
        await rig.look(at: [])
        #expect(await rig.dots() == ["b1"])
    }

    // MARK: Next Agent

    @Test func nextAgentGoesToTheOneWaitingLongestThenFailedThenFinished() async throws {
        let rig = try Rig()
        let m = rig.model, s = rig.server
        m.servers = [s]
        m.results.read(s)
        m.firstSeenWaiting = { ["b2": Date(timeIntervalSince1970: 20), "b3": Date(timeIntervalSince1970: 10)] }
        func next() async -> String? {
            for _ in 0..<5 { await Task.yield() }
            return NextAgent.pick(m)?.id
        }
        #expect(await next() == nil)
        rig.set("b1", "done", "2026-12-27T10:00:00Z")
        rig.set("b2", "done", "2026-12-27T09:00:00.25Z")
        rig.set("b3", "error", "2026-12-27T11:00:00Z")
        for _ in 0..<5 { await Task.yield() }
        #expect(NextAgent.stops(m).map(\.id) == ["b3", "b2", "b1"])
        rig.set("b2", "blocked", "1")
        #expect(await next() == "b2")
        rig.set("b3", "blocked", "1")
        #expect(await next() == "b3")

        // Not to a pane on screen, nor one whose state isn't known, nor one that has exited.
        let tab = Selection(serverID: s.id, sessionID: "s1", windowID: "w2")
        m.selection = tab
        m.awake.panes = .init(tab: tab, blocks: ["b3"])
        #expect(await next() == "b2")
        var gone = try #require(s.meta["b2"])
        gone.exited = true
        s.meta["b2"] = gone
        #expect(await next() == "b1")

        // Changed a moment ago, before the list shows it; then closed.
        s.handleBlockEvent(sessionID: "s1", [
            "block_id": "b1", "name": "program_status_changed",
            "payload": ["id": "", "record": ["state": "working", "app": "claude"] as JSONObject] as JSONObject])
        #expect(NextAgent.stops(m).map(\.id) == ["b1"])
        #expect(await next() == nil)
        s.applyPendingMeta()
        rig.set("b1", "done", "2026-12-27T12:00:00Z")
        #expect(await next() == "b1")
        rig.show(["b2", "b3"])
        #expect(await next() == nil)
        rig.show(["b1", "b2", "b3"])
        #expect(await next() == "b1")
        s.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        #expect(await next() == nil)
    }

    @Test func aResultThatWasSeenIsNoStop() async throws {
        let rig = try Rig()
        rig.model.servers = [rig.server]
        rig.model.results.read(rig.server)
        rig.set("b1", "done", "1")
        for _ in 0..<5 { await Task.yield() }
        #expect(NextAgent.stops(rig.model).map(\.id) == ["b1"])
        rig.model.results.look([.init(server: Rig.id, block: "b1")], due: [])
        #expect(NextAgent.stops(rig.model).isEmpty)
    }

    @Test func reportTimesAreReadAsEachSystemWritesThem() throws {
        let utc = try #require(NextAgent.date("2026-12-06T08:41:07Z"))
        #expect(NextAgent.date("2026-12-06T03:41:07-05:00") == utc)
        let windows = try #require(NextAgent.date("2026-12-06T03:41:07.5165894-05:00"))
        #expect(abs(windows.timeIntervalSince(utc) - 0.5165894) < 0.0001)
        #expect(NextAgent.date("yesterday") == nil)
        #expect(NextAgent.precedes(.init(why: .waits, since: nil), .init(why: .finished, since: utc)))
        #expect(NextAgent.precedes(.init(why: .finished, since: utc), .init(why: .finished, since: nil)))
    }

    // MARK: What is kept

    private func file() -> URL {
        URL.temporaryDirectory.appendingPathComponent("seen-\(UUID().uuidString)").appendingPathComponent("seen.json")
    }

    private func loaded(_ rig: Rig) async -> Bool {
        rig.results.load()
        return await Poll.until { rig.results.computers[Rig.id] != nil ? true : nil } ?? false
    }

    @Test func aRelaunchKnowsWhatWasSeenAndWhatFinishedMeanwhile() async throws {
        let url = file()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = try Rig(store: SeenResultsStore(file: url), results: ["b1": ("done", "1"), "b2": ("done", "1")])
        #expect(await first.dots() == [], "nothing is known before the file is read")
        #expect(await loaded(first))
        #expect(await first.dots() == [])
        await first.results.flush()

        let words = try String(contentsOf: url, encoding: .utf8)
        #expect(!words.contains("tests") && !words.contains("claude") && !words.contains("desk"), "ids and times only")
        #expect(words.contains("b1"))

        let second = try Rig(store: SeenResultsStore(file: url), results: ["b1": ("done", "2"), "b2": ("done", "1")])
        #expect(await loaded(second))
        #expect(await second.dots() == ["b1"])
    }

    @Test func aDamagedFileBeginsAnew() async throws {
        let url = file()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"x\":".utf8).write(to: url)
        let rig = try Rig(store: SeenResultsStore(file: url), results: ["b1": ("done", "1")])
        #expect(await loaded(rig))
        #expect(await rig.dots() == [])
    }

    @Test func goneComputersAndPanesAreLetGo() async throws {
        let rig = try Rig(results: ["b1": ("done", "1")])
        rig.results.keep([Rig.id])
        #expect(rig.results.computers[Rig.id]?.seen["b1"] != nil)
        // A pane that is closed and brought back by Undo has nothing new to say.
        rig.show(["b2", "b3"])
        rig.server.agentsWereRead()
        rig.show(["b1", "b2", "b3"])
        rig.server.agentsWereRead()
        #expect(await rig.dots() == [])
        rig.results.keep([])
        #expect(rig.results.computers.isEmpty)

        let known = ComputerResults(seen: ["b1": [ResultRef(record: "", at: "1")], "b9": [ResultRef(record: "", at: "1")]],
                                    pending: ["b2", "b8"])
        let left = ResultRules.prune(known, panes: ["b1", "b2"])
        #expect(Array(left.seen.keys) == ["b1"] && left.pending == ["b2"])
    }

    /// Counts what an observer would draw again.
    private final class Drawn: @unchecked Sendable {
        // `@unchecked`: written and read on the main actor only.
        private(set) var count = 0
        func bump() { count += 1 }
    }
}
