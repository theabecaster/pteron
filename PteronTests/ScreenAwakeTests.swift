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

    @Test func theTimerIsGivenBackByItselfAndNotBeforeAKeyTypedMeanwhileAllows() async throws {
        let rig = Rig(), awake = owner(rig)
        awake.update(phase: .active, lowPower: false, working: true)
        rig.now = 899.9
        awake.update(phase: .active, lowPower: false, working: true)
        // Typed just before the end: the wake finds a new end.
        awake.acted()
        rig.now = 900.1
        try await Task.sleep(for: .seconds(0.5))
        #expect(rig.writes == [true])

        rig.now = 1799.8
        awake.update(phase: .active, lowPower: false, working: true)
        rig.now = 1800
        for _ in 0..<100 where rig.writes.count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(rig.writes == [true, false])
        awake.acted()
        #expect(rig.writes == [true, false, true])
        awake.update(phase: .background, lowPower: false, working: false)
    }

    // MARK: Which agents count

    /// A computer whose tab w1 holds b1 (idle) and b2 (working), with w1 on screen.
    private func fixture() throws -> (AppModel, ServerConnection) {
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
        m.selection = tab
        m.awake.panes = .init(tab: tab, blocks: ["b1", "b2"])
        return (m, s)
    }

    @Test func onlyAnAgentInViewCounts() throws {
        let (m, _) = try fixture()
        let tab = try #require(m.selection)
        #expect(AwakeWatcher.working(m))
        m.awake.panes = .init(tab: tab, blocks: ["b1"])
        #expect(!AwakeWatcher.working(m), "a hidden split or a minimized float")
        m.awake.panes = .init(tab: tab, blocks: ["b1", "b2"])
        m.showSettings = true
        #expect(!AwakeWatcher.working(m), "covered")
        m.showSettings = false
        m.selection = Selection(serverID: tab.serverID, sessionID: "s1", windowID: "w2")
        #expect(!AwakeWatcher.working(m), "the tab left")
    }

    @Test func aStateThatMayBeOldDoesNotCount() throws {
        let (m, s) = try fixture()
        s.waking = true
        #expect(!AwakeWatcher.working(m), "the connection is being made again, while the phase stays online")
        s.waking = false
        #expect(AwakeWatcher.working(m))
        s.synced = false
        #expect(!AwakeWatcher.working(m))
        s.synced = true
        s.phase = .idle
        #expect(!AwakeWatcher.working(m))
    }

    @Test func aPaneNotReadSinceTheConnectDoesNotCount() throws {
        let (m, s) = try fixture()
        s.control.onStateChange?(.connecting)
        s.statusesNotApplied("s1", "b2", failed: true)
        s.phase = .online
        s.synced = true
        s.waking = false
        s.agentsWereRead()
        #expect(s.agentStatesKnown && s.unreadStates == ["b2"])
        #expect(!AwakeWatcher.working(m))
    }

    // MARK: What a person did

    @Test func aTabTheAppOpenedByItselfRenewsNothing() throws {
        let (m, s) = try fixture()
        let rig = Rig()
        let awake = owner(rig)
        m.awake = awake
        awake.update(phase: .active, lowPower: false, working: true)
        rig.now = 901
        awake.update(phase: .active, lowPower: false, working: true)
        m.select(s, session: "s1", window: "w1", byUser: false)
        #expect(rig.writes == [true, false])
        m.select(s, session: "s1", window: "w1")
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
}
