import Foundation
import RexKit
import SwiftUI
import Testing
@testable import Pteron

/// The screen stays on while an agent in view works: how long, what renews it, which agents
/// count, and the one owner of the idle timer.
@MainActor
struct ScreenAwakeTests {
    // MARK: The rule

    private let working = AgentAwake.Input(active: true, working: true)
    private let idle = AgentAwake.Input(active: true)

    /// In front since 0 with a working agent in view.
    private func watching() -> AgentAwake {
        var a = AgentAwake()
        a.acted(now: 0)
        a.update(working, now: 0)
        return a
    }

    @Test func lastsFifteenMinutesSinceThePersonActed() {
        var a = watching()
        #expect(a.end(now: 0) == 900)
        #expect(a.end(now: 899) == 900)
        #expect(a.end(now: 900) == nil)
        a.acted(now: 1000)
        #expect(a.end(now: 1000) == 1900, "a key or a tap starts it again")
    }

    @Test func anAgentThatStartsAgainRenewsNothing() {
        var a = watching()
        // Two minutes of work, two of rest, over and over, with nobody there.
        for t in stride(from: 120.0, to: 3600, by: 240) {
            a.update(idle, now: t)
            a.update(working, now: t + 120)
            let end = a.end(now: t + 120)
            #expect(end == (t + 120 < 900 ? 900 : nil))
        }
    }

    @Test func theTailIsSixtySecondsInsideTheLimit() {
        var a = watching()
        a.update(idle, now: 100)
        #expect(a.end(now: 100) == 160)
        #expect(a.end(now: 160) == nil)

        var late = watching()
        late.update(idle, now: 880)
        #expect(late.end(now: 880) == 900)

        var over = watching()
        over.update(idle, now: 950)
        over.acted(now: 951)
        #expect(over.end(now: 951) == nil, "it had ended before the agent stopped: no tail")
    }

    @Test func leavingAndLowPowerEndItAtOnceWithNoTail() {
        for out in [AgentAwake.Input(active: false, working: true), AgentAwake.Input(active: true, lowPower: true, working: true)] {
            var a = watching()
            a.update(out, now: 10)
            #expect(a.end(now: 10) == nil)
            a.update(idle, now: 11)
            #expect(a.end(now: 11) == nil)
        }
    }

    // MARK: The owner

    private final class Rig {
        var now: TimeInterval = 0
        var writes: [Bool] = []
    }

    private func owner(_ rig: Rig) -> ScreenAwake {
        ScreenAwake(clock: { rig.now }, write: { rig.writes.append($0) })
    }

    @Test func theBoardAndTheAgentShareTheTimer() {
        let rig = Rig(), awake = owner(rig)
        awake.want(.board, false)
        #expect(rig.writes.isEmpty)
        awake.want(.board, true)
        awake.update(phase: .active, lowPower: false, working: true)
        awake.want(.board, false)
        #expect(rig.writes == [true], "the board goes, the agent still works")
        awake.update(phase: .background, lowPower: false, working: true)
        #expect(rig.writes == [true, false])
    }

    @Test func onlyAReturnFromTheBackgroundRenews() {
        let rig = Rig(), awake = owner(rig)
        awake.update(phase: .active, lowPower: false, working: true)
        rig.now = 901
        awake.update(phase: .inactive, lowPower: false, working: true)
        awake.update(phase: .active, lowPower: false, working: true)
        #expect(rig.writes == [true, false], "Control Center is no return")
        awake.update(phase: .background, lowPower: false, working: true)
        awake.update(phase: .active, lowPower: false, working: true)
        #expect(rig.writes == [true, false, true])
    }

    /// Sleeps only the test ends, in the order they began.
    @MainActor private final class Sleeper {
        private(set) var asked: [TimeInterval] = []
        private var sleeping: [CheckedContinuation<Void, Never>] = []

        func sleep(_ seconds: TimeInterval) async {
            asked.append(seconds)
            await withCheckedContinuation { sleeping.append($0) }
        }

        /// Until the `n`-th sleep has begun.
        func began(_ n: Int) async {
            for _ in 0..<1000 where asked.count < n { await Task.yield() }
        }

        /// Ends every sleep and lets what waited for them run.
        func wake() async {
            for s in sleeping { s.resume() }
            sleeping = []
            for _ in 0..<20 { await Task.yield() }
        }
    }

    @Test func aKeyTypedMeanwhileMovesTheEndAndTheTimerIsStillGivenBack() async throws {
        let rig = Rig(), sleeper = Sleeper()
        let awake = ScreenAwake(clock: { rig.now }, write: { rig.writes.append($0) }, sleep: { await sleeper.sleep($0) })
        awake.update(phase: .active, lowPower: false, working: true)
        await sleeper.began(1)
        // A key only notes the time: no new sleep.
        rig.now = 600
        awake.acted()
        #expect(sleeper.asked == [900.05])

        // The first wake finds the end moved, and sleeps again until then.
        rig.now = 900.05
        await sleeper.wake()
        await sleeper.began(2)
        #expect(rig.writes == [true])
        #expect(sleeper.asked.count == 2 && abs((sleeper.asked.last ?? 0) - 600) < 0.001)

        // Nothing else tells the owner anything: the second wake alone gives the timer back.
        rig.now = 1500.05
        await sleeper.wake()
        #expect(rig.writes == [true, false])
        awake.acted()
        #expect(rig.writes == [true, false, true])
        await sleeper.began(3)
        awake.update(phase: .background, lowPower: false, working: false)
        await sleeper.wake()
    }

    // MARK: Which agents count

    /// A computer whose tab w1 holds b1 (idle) and b2 (working), with w1 on screen.
    private func fixture() async throws -> (AppModel, ServerConnection) {
        let name = "PteronTests.\(UUID().uuidString)"
        let d = try #require(UserDefaults(suiteName: name))
        d.removePersistentDomain(forName: name)
        let m = AppModel(prefs: Prefs(defaults: d), connect: false)
        let s = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                 prefs: m.prefs, notifier: m.notifier, deviceID: "a1b2c3d4")
        m.servers = [s]
        let blocks: [JSONObject] = ["b1", "b2"].map { ["block_id": $0, "creator_name": "com.superlogical.terminal"] }
        let tiled: JSONObject = ["kind": "tiled", "blocks": blocks]
        let window: JSONObject = ["window_id": "w1", "layers": [tiled]]
        s.sessions = [SessionEntry(id: "s1", label: "s1")]
        s.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "active_window_id": "w1", "windows": [window]])]
        for (b, state) in [("b1", "idle"), ("b2", "working")] {
            var meta = BlockMeta()
            meta.statuses = ["claude": ProgramStatus(["id": "claude", "app": "claude", "state": state])]
            s.meta[b] = meta
        }
        s.phase = .online
        s.synced = true
        s.agentsWereRead()
        let tab = Selection(serverID: s.id, sessionID: "s1", windowID: "w1")
        m.front.selection = tab
        m.front.shownPanes = .init(tab: tab, blocks: ["b1", "b2"])
        for b in ["b1", "b2"] { m.awake.pane(.init(server: s.id, block: b), inView: true) }
        await mainTurn()
        return (m, s)
    }

    @Test func onlyAnAgentInViewCounts() async throws {
        let (m, s) = try await fixture()
        let tab = try #require(m.front.selection)
        #expect(AwakeWatcher.working(m.front))
        m.front.shownPanes = .init(tab: tab, blocks: ["b1"])
        #expect(!AwakeWatcher.working(m.front), "a hidden split or a minimized float")
        m.front.shownPanes = .init(tab: tab, blocks: ["b1", "b2"])
        m.awake.pane(.init(server: s.id, block: "b2"), inView: false)
        await mainTurn()
        #expect(!AwakeWatcher.working(m.front), "covered")
        m.awake.pane(.init(server: s.id, block: "b2"), inView: true)
        await mainTurn()
        #expect(AwakeWatcher.working(m.front))
        m.front.selection = Selection(serverID: tab.serverID, sessionID: "s1", windowID: "w2")
        #expect(!AwakeWatcher.working(m.front), "the tab left")
    }

    @Test func aStateThatMayBeOldDoesNotCount() async throws {
        let (m, s) = try await fixture()
        s.waking = true
        #expect(!AwakeWatcher.working(m.front), "the connection is being made again, while the phase stays online")
        s.waking = false
        #expect(AwakeWatcher.working(m.front))
        s.synced = false
        #expect(!AwakeWatcher.working(m.front))
        s.synced = true
        s.phase = .idle
        #expect(!AwakeWatcher.working(m.front))
    }

    @Test func aPaneNotReadSinceTheConnectDoesNotCount() async throws {
        let (m, s) = try await fixture()
        s.control.onStateChange?(.connecting)
        s.statusesNotApplied("s1", "b2", failed: true)
        s.phase = .online
        s.synced = true
        s.waking = false
        s.agentsWereRead()
        #expect(s.agentStatesKnown && s.unreadStates == ["b2"])
        #expect(!AwakeWatcher.working(m.front))
    }

    @Test func aPaneWhoseProgramExitedDoesNotCount() async throws {
        let (m, s) = try await fixture()
        s.handleBlockEvent(sessionID: "s1", ["block_id": "b2", "name": "child_exited", "payload": ["exit_code": 0] as JSONObject])
        for _ in 0..<100 where AwakeWatcher.working(m.front) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(s.agentKeys.first { $0.blockID == "b2" }?.state == "working", "its record still says so")
        #expect(!AwakeWatcher.working(m.front))
    }

    // MARK: When the views hear of a pane

    private static let pane = ScreenAwake.Pane(server: UUID(), block: "b1")

    /// Counts the writes to `inView` its readers hear of.
    @MainActor private final class Heard {
        private(set) var count = 0
        private let awake: ScreenAwake

        init(_ awake: ScreenAwake) {
            self.awake = awake
            watch()
        }

        private func watch() {
            withObservationTracking { _ = awake.inView } onChange: { [weak self] in
                // The write is on the main actor, as `ScreenAwake` is.
                MainActor.assumeIsolated {
                    self?.count += 1
                    DispatchQueue.main.async { self?.watch() }
                }
            }
        }
    }

    /// A pane speaks inside SwiftUI's update of its view: nothing observed is written there.
    @Test func aPanesWordIsWrittenOutsideTheCall() async {
        let awake = ScreenAwake(write: { _ in }), heard = Heard(awake)
        awake.pane(Self.pane, inView: true)
        #expect(heard.count == 0)
        #expect(awake.inView.isEmpty)
        #expect(awake.inViewNow == [Self.pane])
        await mainTurn()
        #expect(heard.count == 1)
        #expect(awake.inView == [Self.pane])
    }

    /// Nor read: the pane's view would be drawn again for every pane that comes or goes.
    @Test func aPanesWordReadsNothingObserved() async {
        let awake = ScreenAwake(write: { _ in })
        @MainActor final class Flag { var up = false }
        let again = Flag()
        withObservationTracking { awake.pane(Self.pane, inView: true) } onChange: { MainActor.assumeIsolated { again.up = true } }
        await mainTurn()
        #expect(awake.inView == [Self.pane])
        #expect(!again.up)
    }

    /// Covered, or gone, before the turn runs: it never counts as seen.
    @Test func aPaneCoveredOrGoneBeforeTheTurnWasNeverInView() async {
        let awake = ScreenAwake(write: { _ in }), heard = Heard(awake)
        awake.pane(Self.pane, inView: true)
        awake.pane(Self.pane, inView: false)
        #expect(awake.inViewNow.isEmpty)
        await mainTurn()
        #expect(heard.count == 0)
        #expect(awake.inView.isEmpty)
    }

    @Test func aPaneCoveredAndShownAgainInOneTurnStaysInView() async {
        let awake = ScreenAwake(write: { _ in })
        awake.pane(Self.pane, inView: true)
        await mainTurn()
        let heard = Heard(awake)
        awake.pane(Self.pane, inView: false)
        awake.pane(Self.pane, inView: true)
        await mainTurn()
        #expect(heard.count == 0)
        #expect(awake.inView == [Self.pane])
        // And the next word is heard.
        awake.pane(Self.pane, inView: false)
        await mainTurn()
        #expect(awake.inView.isEmpty)
    }

    // MARK: What a person did

    @Test func aTabTheAppOpenedByItselfRenewsNothing() async throws {
        let (m, s) = try await fixture()
        let rig = Rig()
        let awake = owner(rig)
        m.awake = awake
        awake.update(phase: .active, lowPower: false, working: true)
        rig.now = 901
        awake.update(phase: .active, lowPower: false, working: true)
        m.front.select(s, session: "s1", window: "w1", byUser: false)
        #expect(rig.writes == [true, false])
        m.front.select(s, session: "s1", window: "w1")
        #expect(rig.writes == [true, false, true])
        awake.update(phase: .background, lowPower: false, working: false)
    }

    @Test func inputCountsAsUse() {
        let control = RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test"))
        let host = TerminalHost(stream: TerminalStream(control: control, sessionID: "s", blockID: "b"), sizing: .mirror,
                                fontSize: 12, theme: ThemeStore.fallback)
        var uses = 0
        host.onUse = { uses += 1 }
        host.engineSend([0x61])
        #expect(uses == 1)
        host.engineSendReport([0x1b])
        #expect(uses == 1, "a focus report is nobody's act")
    }

    /// A key ran an action of the configuration file, and its answer, which asks the app for
    /// actions of its own, comes ten minutes later: the end stays 15 minutes after the key.
    @Test func aLateAnswerRenewsNothing() async throws {
        let (m, s) = try await fixture()
        let rig = Rig()
        let awake = owner(rig)
        m.awake = awake
        awake.update(phase: .active, lowPower: false, working: true)
        let host = TerminalHost(stream: TerminalStream(control: s.control, sessionID: "s1", blockID: "b2"), sizing: .mirror,
                                fontSize: 12, theme: ThemeStore.fallback)
        host.onUse = { awake.acted() }
        host.onCommand = { m.front.perform($0) }
        rig.now = 100
        host.runFromPalette("dev-layout", args: nil, title: "Dev Layout", run: ServerRun(left: {}, ended: { _ in }), skipped: { _ in })

        rig.now = 700
        #expect(host.performQueued([["action": "pane.send_key", "args": ["key": "ctrl+c"] as JSONObject],
                                    ["action": "client.tab.next"]]) == 0)
        // The command runs a turn later, and what it starts may take longer still.
        let request = try #require(m.front.lastCommand)
        #expect(request.command == .nextTab && !request.byPerson)
        await ActOrigin.$byPerson.withValue(request.byPerson) {
            Task { @MainActor in
                m.front.select(s, session: "s1", window: "w1")
                m.focusedPane["w1"] = "b2"
            }
        }.value

        rig.now = 999
        awake.update(phase: .active, lowPower: false, working: true)
        #expect(rig.writes == [true])
        rig.now = 1000
        awake.update(phase: .active, lowPower: false, working: true)
        #expect(rig.writes == [true, false], "15 minutes after the key")

        m.front.perform(.nextTab)
        #expect(m.front.lastCommand?.byPerson == true)
        host.engineSend([0x61])
        #expect(rig.writes == [true, false, true], "the next key is the person's")
        awake.update(phase: .background, lowPower: false, working: false)
    }

    /// Under the lock's cover a working agent keeps nothing on, and no tail runs there.
    @Test func theLockLetsTheScreenSleep() {
        #expect(AwakeWatcher.phase(.active, hidden: true) == .inactive && AwakeWatcher.phase(.active, hidden: false) == .active)
        #expect(AwakeWatcher.phase(.background, hidden: true) == .background)
    }
}

/// Lets what waits for the next main turn run (`ScreenAwake.pane`).
@MainActor
func mainTurn() async {
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
}
