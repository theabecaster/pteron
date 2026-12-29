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

        /// The waits before a write, and what holds them.
        let waits: Waits
        let disk = Clock()

        init(store: SeenResultsStore? = nil, results states: [String: (String, String)] = [:], unread: Set<String> = []) throws {
            let suite = "seen-results-\(UUID().uuidString)"
            let d = try #require(UserDefaults(suiteName: suite))
            d.removePersistentDomain(forName: suite)
            model = AppModel(prefs: Prefs(defaults: d), connect: false)
            server = ServerConnection(config: ServerConfig(id: Self.id, name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: model.prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
            let waits = Waits()
            results = SeenResults(store: store, sleep: { [clock] _ in await clock.sleep() },
                                  settle: { [disk] d in waits.asked.append(d); await disk.sleep() })
            self.waits = waits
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
            for b in unread { server.statusesNotApplied(b) }
            server.agentsWereRead()
        }

        static let id = UUID(uuidString: "00000000-0000-0000-0000-0000000000d1")!

        /// The panes in tab w1, all tiled.
        func showOnly(_ blocks: [String]) {
            let window: JSONObject = ["window_id": "w1", "layers": [["kind": "tiled", "blocks": blocks.map(FloatsTests.block)] as JSONObject]]
            server.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "active_window_id": "w1", "windows": [window]])]
        }

        /// Connected again, with the status reads of these panes failing.
        func reconnect(unread: Set<String>) {
            server.control.onStateChange?(.connecting)
            for b in unread { server.statusesNotApplied(b) }
            server.phase = .online
            server.synced = true
            server.waking = false
            server.agentsWereRead()
        }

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
        func hear(_ block: String, _ state: String, _ at: String, record: String = "") {
            server.handleBlockEvent(sessionID: "s1", [
                "block_id": block, "name": "program_status_changed",
                "payload": ["id": record, "record": ["state": state, "app": "claude", "msg": "All tests pass",
                                                 "updated_at": at] as JSONObject] as JSONObject])
            server.applyPendingMeta()
        }

        /// Nothing is under way any more, so what is not there now does not come by itself.
        ///
        /// A sleeper that is woken comes back through the threads all tasks share, which may take
        /// any time, and says so (`Clock.waking`); it does all it does before its next sleep in
        /// that same turn of the main actor. A task made on the main actor starts there, in its
        /// place in the main queue: after a turn of that queue, the rows are up to date and each
        /// second and each write that was asked for has come to its wait.
        func settled(_ at: SourceLocation = #_sourceLocation) async {
            let woke = await eventually { clock.waking == 0 }
            #expect(woke, "a woken sleeper never came back", sourceLocation: at)
            await mainTurn()
        }

        /// The panes whose rows show a dot.
        func dots() async -> [String] {
            await settled()
            return server.agentKeys.filter { results.isNew($0, on: server) }.map(\.blockID)
        }

        /// What `ResultLooker` does when anything it reads changes.
        func look(at blocks: Set<String>) async {
            await settled()
            inView = Set(blocks.map { .init(server: server.id, block: $0) })
            results.look(inView, due: results.due(in: inView, on: [server]))
            await settled()
        }

        /// One step of the second is up for every look under way.
        func step(_ n: Int = 1) async {
            for _ in 0..<n {
                clock.wake()
                await settled()
            }
        }

        /// The whole second is.
        func second() async { await step(ResultRules.steps) }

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
            await settled()
        }
    }

    @MainActor
    final class Waits { var asked: [Duration] = [] }

    @MainActor
    final class Clock {
        private(set) var sleeping: [CheckedContinuation<Void, Never>] = []
        /// How many were woken and have not gone on yet.
        private(set) var waking = 0

        func sleep() async {
            await withCheckedContinuation { sleeping.append($0) }
            waking -= 1
        }

        func wake() {
            let due = sleeping
            sleeping = []
            waking += due.count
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
        rig.reconnect(unread: ["b1"])
        #expect(rig.server.agentStatesKnown && rig.server.unreadStates == ["b1"])
        #expect(await rig.dots() == [])
        await rig.look(at: ["b1"])
        #expect(rig.clock.sleeping.isEmpty, "and looking at it clears nothing")
        await rig.look(at: [])
        // Read at last: it is as new as it was.
        rig.server.statusesApplied("b1")
        #expect(await rig.dots() == ["b1"])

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

    /// Two programs report in one pane, and both repeat before the pane is looked at. The newer
    /// time of the one its row shows is the one a read gives after a reconnect.
    @Test func repeatsOfTwoProgramsAreKeptApart() async throws {
        let rig = try Rig()
        rig.hear("b1", "error", "1", record: "a")
        rig.hear("b1", "error", "3", record: "a")
        rig.hear("b1", "done", "2", record: "b")
        rig.hear("b1", "done", "4", record: "b")
        #expect(await rig.dots() == ["b1"])
        await rig.look(at: ["b1"])
        await rig.second()
        await rig.look(at: [])
        #expect(await rig.dots() == [])

        rig.server.agentsWentStale()
        var m = BlockMeta()
        for (id, state, at) in [("a", "error", "3"), ("b", "done", "4")] {
            m.statuses[id] = ProgramStatus(["state": state, "app": "claude", "msg": "All tests pass", "updated_at": at])
        }
        rig.server.meta["b1"] = m
        rig.server.agentsWereRead()
        #expect(rig.server.agentKeys.first?.result == ResultRef(record: "a", at: "3"))
        #expect(await rig.dots() == [])
    }

    @Test func aPaneOfTwoProgramsShowsNeitherResultTwice() {
        var known = ComputerResults()
        let a = ResultRef(record: "a", at: "1"), b = ResultRef(record: "b", at: "2")
        ResultRules.see([a], block: "p", in: &known)
        ResultRules.see([b], block: "p", in: &known)
        #expect(!ResultRules.isNew(a, block: "p", in: known) && !ResultRules.isNew(b, block: "p", in: known))
        for i in 0..<50 { ResultRules.see([ResultRef(record: "a", at: "x\(i)")], block: "p", in: &known) }
        #expect(known.seen["p"]?.map(\.at) == ["2", "x48", "x49"], "one that reports often pushes out no other")
        for i in 0..<50 { ResultRules.see([ResultRef(record: "r\(i)", at: "1")], block: "p", in: &known) }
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
        func seen() -> [String]? { rig.results.computers[Rig.id]?.seen["b1"]?.map(\.at) }
        rig.aside = ["b1"]
        await rig.look(at: ["b1"])
        await rig.step(ResultRules.steps - 1)
        // It comes on screen right before a second is up: its own second starts there.
        rig.aside = []
        await rig.step(ResultRules.steps)
        #expect(seen() == nil)
        // Off screen for a step: it starts over.
        rig.aside = ["b1"]
        await rig.step()
        rig.aside = []
        await rig.step(ResultRules.steps)
        #expect(seen() == nil)
        await rig.step()
        #expect(seen() == ["1"])
    }

    /// Mostly under a floating window: it is no pane in view, so its dot stays, its second never
    /// starts, and Next Agent goes to it, until the person is in it.
    @Test func aPaneUnderAFloatingWindowIsNotInView() async throws {
        let rig = try Rig()
        let m = rig.model, s = rig.server
        m.servers = [s]
        m.results.read(s)
        let tab = Selection(serverID: s.id, sessionID: "s1", windowID: "w1")
        let b1 = ScreenAwake.Pane(server: s.id, block: "b1"), b2 = ScreenAwake.Pane(server: s.id, block: "b2")
        m.front.selection = tab
        for p in [b1, b2] { m.awake.pane(p, inView: true) }
        await mainTurn()
        m.front.shownPanes = .init(tab: tab, blocks: ["b1", "b2"])
        #expect(ResultLooker.panes(m.front) == [b1, b2])
        m.front.shownPanes = .init(tab: tab, blocks: ["b1", "b2"], covered: ["b1"])
        #expect(ResultLooker.panes(m.front) == [b2])

        rig.set("b1", "done", "1")
        rig.set("b3", "done", "2")
        await rig.settled()
        m.focusedPane["w1"] = "b2"
        #expect(NextAgent.pick(m.front)?.id == "b1")
        m.focusedPane["w1"] = "b1"
        #expect(NextAgent.pick(m.front)?.id == "b3", "it has the keyboard already: going there again changes nothing")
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
            await rig.settled()
            return NextAgent.pick(m.front)?.id
        }
        #expect(await next() == nil)
        rig.set("b1", "done", "2026-12-27T10:00:00Z")
        rig.set("b2", "done", "2026-12-27T09:00:00.25Z")
        rig.set("b3", "error", "2026-12-27T11:00:00Z")
        await rig.settled()
        #expect(NextAgent.stops(m.front).map(\.id) == ["b3", "b2", "b1"])
        rig.set("b2", "blocked", "1")
        #expect(await next() == "b2")
        rig.set("b3", "blocked", "1")
        #expect(await next() == "b3")

        // Not to a pane on screen, nor one whose state isn't known, nor one that has exited.
        let tab = Selection(serverID: s.id, sessionID: "s1", windowID: "w2")
        m.front.selection = tab
        m.front.shownPanes = .init(tab: tab, blocks: ["b3"])
        #expect(await next() == "b2")
        var gone = try #require(s.meta["b2"])
        gone.exited = true
        s.meta["b2"] = gone
        #expect(await next() == "b1")

        // Changed a moment ago, before the list shows it; then closed.
        s.handleBlockEvent(sessionID: "s1", [
            "block_id": "b1", "name": "program_status_changed",
            "payload": ["id": "", "record": ["state": "working", "app": "claude"] as JSONObject] as JSONObject])
        #expect(NextAgent.stops(m.front).map(\.id) == ["b1"])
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

    /// The layout changed on the server and wasn't read since: a pane there may be gone. The next
    /// one elsewhere is taken.
    @Test func aSessionWhoseLayoutChangedIsPassedOver() async throws {
        let rig = try Rig()
        let m = rig.model, s = rig.server
        m.servers = [s]
        s.sessions.append(SessionEntry(id: "s2", label: "s2"))
        s.views["s2"] = SessionView(["revision": 1, "session_id": "s2", "windows": [
            ["window_id": "w9", "layers": [["kind": "tiled", "blocks": [FloatsTests.block("b9")]] as JSONObject]] as JSONObject]])
        m.results.read(s)
        rig.set("b1", "error", "1")
        rig.set("b9", "done", "1")
        await rig.settled()
        #expect(NextAgent.pick(m.front)?.id == "b1")
        s.handle(event: ["type": "session_event", "payload": [
            "session_id": "s1", "event": ["type": "block_closed", "payload": ["block_id": "b1"]] as JSONObject] as JSONObject])
        #expect(s.views["s1"]?.window("w1")?.block("b1") != nil, "the old layout stands until the read")
        #expect(NextAgent.pick(m.front)?.id == "b9")
    }

    /// Jump to Waiting asks what Next Agent asks, but for a waiting agent on screen.
    @Test func jumpToWaitingGoesOnlyWhereTheAgentIsKnownToWait() async throws {
        let rig = try Rig(results: ["b1": ("blocked", "1"), "b2": ("working", "1"), "b3": ("blocked", "1")])
        let m = rig.model, s = rig.server
        m.servers = [s]
        m.firstSeenWaiting = { ["b1": Date(timeIntervalSince1970: 10), "b3": Date(timeIntervalSince1970: 20)] }
        m.results.read(s)
        await rig.settled()
        func jump() -> String? { NextAgent.pick(m.front, waitingOnScreen: true)?.id }
        #expect(jump() == "b1")
        let tab = Selection(serverID: s.id, sessionID: "s1", windowID: "w1")
        m.front.selection = tab
        m.front.shownPanes = .init(tab: tab, blocks: ["b1", "b2"])
        #expect(jump() == "b1", "also on screen")
        #expect(NextAgent.pick(m.front)?.id == "b3")
        m.front.shownPanes = nil

        // Connected again without b1's records, and b2 finished: b1's old question holds nobody up.
        rig.reconnect(unread: ["b1", "b3"])
        rig.set("b2", "done", "2")
        await rig.settled()
        #expect(s.agentKeys.first?.state == "blocked", "the row still says so")
        #expect(jump() == "b2")
        s.phase = .offline(ConnectionProblem(kind: .notAnswering, detail: "test"))
        #expect(jump() == nil)
    }

    /// A pane in a floating window minimized on the computer is a stop only where the app can show
    /// the window again.
    @Test func aMinimizedPaneIsAStopOnlyWhereItCanBeShown() async throws {
        let rig = try Rig()
        let m = rig.model, s = rig.server
        m.servers = [s]
        let tiled: JSONObject = ["kind": "tiled", "blocks": [FloatsTests.block("b1")]]
        let window: JSONObject = ["window_id": "w1", "layers": [tiled, FloatsTests.float("layer:m", "b2", [0.1, 0.1, 0.4, 0.4], state: "minimized")]]
        s.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "windows": [window]])]
        m.results.read(s)
        rig.set("b1", "done", "2")
        rig.set("b2", "error", "1")
        await rig.settled()
        #expect(!s.capabilities.paneSupport.has(.restore))
        #expect(NextAgent.pick(m.front)?.id == "b1")
        s.capabilities.connected(serial: 1, revision: 40, serverRevision: 40, features: [])
        #expect(s.capabilities.paneSupport.has(.restore))
        #expect(NextAgent.pick(m.front)?.id == "b2")
    }

    @Test func aResultThatWasSeenIsNoStop() async throws {
        let rig = try Rig()
        let m = rig.model, s = rig.server
        m.servers = [s]
        m.results.read(s)
        m.results.screen = .init(whenCurrent: { _, body in body() }, current: { _ in 0 },
                                 holds: { s.currentMeta($0.pane.block)?.result == $0.result })
        func stops() async -> [String] {
            await rig.settled()
            return NextAgent.stops(m.front).map(\.id)
        }
        rig.set("b1", "done", "1")
        #expect(await stops() == ["b1"])
        let pane: Set<ScreenAwake.Pane> = [.init(server: Rig.id, block: "b1")]
        // In view, left before the second is up: still a stop. This second is a real one, so
        // nothing is waited for within it.
        m.results.look(pane, due: m.results.due(in: pane, on: [s]))
        #expect(NextAgent.stops(m.front).isEmpty)
        m.results.look([], due: [])
        #expect(await stops() == ["b1"])
        // Seen, and left.
        m.results.look(pane, due: m.results.due(in: pane, on: [s]))
        try #require(await eventually { m.results.due(in: pane, on: [s]).isEmpty })
        m.results.look([], due: [])
        #expect(await stops() == [])
        rig.set("b1", "done", "2")
        #expect(await stops() == ["b1"])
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
        return await eventually { rig.results.computers[Rig.id] != nil }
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

    /// A reply from a notification, in a launch the system made for it: nothing was read, and the
    /// app may end right after.
    @Test func aResultAnsweredInTheBackgroundIsSeenByTheNextLaunch() async throws {
        let url = file()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = try Rig(store: SeenResultsStore(file: url), results: ["b1": ("done", "1")])
        #expect(await loaded(first))
        await first.results.flush()

        let background = try Rig(store: SeenResultsStore(file: url), unread: ["b1"])
        await background.results.answered(ResultRef(record: "", at: "2"), in: .init(server: Rig.id, block: "b1"))

        for (at, dots) in [("2", []), ("3", ["b1"])] as [(String, Set<String>)] {
            let next = try Rig(store: SeenResultsStore(file: url), results: ["b1": ("done", at)])
            #expect(await loaded(next))
            #expect(await Set(next.dots()) == dots, "\(at)")
        }
    }

    /// An agent that says its result again every few seconds, once it was seen, doesn't write the
    /// file each time; what a person sees still does, soon.
    @Test func aRepeatedResultDoesNotWriteTheFileEachTime() async throws {
        let url = file()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let rig = try Rig(store: SeenResultsStore(file: url))
        #expect(await loaded(rig))
        func written() async -> Bool {
            await eventually { FileManager.default.fileExists(atPath: url.path) }
        }
        func see(_ block: String) async {
            rig.hear(block, "done", "1")
            await rig.look(at: [block])
            await rig.second()
            await rig.look(at: [])
        }
        await see("b1")
        await rig.settled()
        #expect(rig.waits.asked == [SeenResults.saveDelay])
        rig.disk.wake()
        #expect(await written())
        try FileManager.default.removeItem(at: url)

        for at in 2...40 {
            rig.hear("b1", "done", "\(at)")
            await rig.settled()
        }
        #expect(rig.waits.asked == [SeenResults.saveDelay, SeenResults.lateDelay])
        #expect(!FileManager.default.fileExists(atPath: url.path))

        await see("b2")
        #expect(rig.waits.asked == [SeenResults.saveDelay, SeenResults.lateDelay, SeenResults.saveDelay])
        rig.disk.wake()
        #expect(await written())

        // Leaving the app writes what waits.
        rig.hear("b1", "done", "41")
        await rig.results.flush()
        #expect(try String(contentsOf: url, encoding: .utf8).contains("\"41\""))
    }

    /// Agent panes made, looked at and closed all day leave only the last few behind.
    @Test func panesThatComeAndGoAreLetGo() async throws {
        let rig = try Rig()
        let many = SeenResults.keptGone + 30
        for i in 0..<many {
            rig.showOnly(["x\(i)"])
            rig.hear("x\(i)", "done", "1")
            await rig.look(at: ["x\(i)"])
            await rig.second()
        }
        await rig.look(at: [])
        let seen = try #require(rig.results.computers[Rig.id]?.seen)
        #expect(seen.count == SeenResults.keptGone + 1)
        #expect(seen["x0"] == nil && seen["x\(many - 1)"] != nil)
        // Undo brings back one of the last.
        rig.showOnly(["x\(many - 2)", "x\(many - 1)"])
        #expect(await rig.dots() == [])

        // A session not read yet: nothing is known to be gone.
        rig.server.sessions.append(SessionEntry(id: "s2", label: "s2"))
        rig.server.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "windows": []])]
        rig.server.agentsWereRead()
        #expect(rig.results.computers[Rig.id]?.seen.count == seen.count)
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
        #expect(ResultRules.gone(["b8", "b1", "b7"], known: known, panes: ["b1", "b2"]) == ["b8", "b9"])
        let left = ResultRules.without(["b8", "b9"], known)
        #expect(Array(left.seen.keys) == ["b1"] && left.pending == ["b2"])
    }

    /// Counts what an observer would draw again.
    private final class Drawn: @unchecked Sendable {
        // `@unchecked`: written and read on the main actor only.
        private(set) var count = 0
        func bump() { count += 1 }
    }
}
