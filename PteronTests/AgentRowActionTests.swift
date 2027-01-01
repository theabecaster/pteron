import Foundation
import GlanceModel
@testable import RexKit
import Testing
@testable import Pteron

/// Enter and Interrupt from an agent's row, against a server: they act on the report the row
/// showed, over the live connection, and type nothing for any other.
@MainActor
@Suite struct AgentRowActionTests {
    static let block = "block:1a"
    static let write = "\(ServerEventsTests.terminal).write"

    nonisolated static func asks(_ at: String?) -> JSONObject {
        var r: JSONObject = ["id": "claude", "app": "claude", "state": "blocked", "kind": "permission", "msg": "Run it?"]
        r["updated_at"] = at
        return r
    }

    static func works(_ msg: String) -> JSONObject { ["id": "claude", "app": "claude", "state": "working", "msg": msg] }

    /// A synced server whose pane reports `record`.
    @MainActor
    final class World {
        let rig: ServerEventsTests.Rig
        let actions = GlanceActions()
        var only: String?
        var onScreen = false

        init(_ record: JSONObject, lock: AppLock? = nil) async throws {
            rig = try await ServerEventsTests.Rig(revision: 33, lock: lock)
            rig.setStatus(AgentRowActionTests.block, [record])
            rig.fake.reply(AgentRowActionTests.write, [:])
            await rig.connect()
            #expect(rig.server.agentsCurrent)
        }

        var server: ServerConnection { rig.server }
        /// What the row shows, which its swipe's buttons hold.
        var shown: AgentReport? { server.reports.value(AgentRowActionTests.block) }
        var typed: [String] { rig.fake.calls(AgentRowActionTests.write).compactMap { $0.obj("args")?.str("data") } }

        /// The pane reports this now, and the phone has heard it.
        func hears(_ record: JSONObject) {
            rig.setStatus(AgentRowActionTests.block, [record])
            server.handleBlockEvent(sessionID: "session:1", ["block_id": AgentRowActionTests.block, "name": "program_status_changed",
                                                             "payload": ["id": "claude", "record": record] as JSONObject])
        }

        /// The pane has this program in front and this title, and the phone has heard it.
        func front(_ program: String, title: String) {
            for (name, payload) in [("title_changed", ["title": title]), ("process_changed", ["foreground": ["name": program] as JSONObject])] as [(String, JSONObject)] {
                server.handleBlockEvent(sessionID: "session:1", ["block_id": AgentRowActionTests.block, "name": name, "payload": payload])
            }
            server.flush()
        }

        func channel(_ report: AgentReport, serial: Int? = nil) -> LiveActionChannel {
            let serial = serial ?? server.connectionSerial
            return LiveActionChannel(server) { [server, only, onScreen] in
                AgentRowGuard.refusal(report, block: AgentRowActionTests.block, on: server, serial: serial, only: only, onScreen: onScreen)
            }
        }

        func act(_ kind: WatchAction.Kind, _ report: AgentReport, serial: Int? = nil) async -> GlanceActions.Answer {
            let target = report.target(server: server.id, session: "session:1", block: AgentRowActionTests.block)
            return await actions.takeFromApp(WatchAction(id: UUID().uuidString, kind: kind, target: target),
                                             working: !report.waits, through: channel(report, serial: serial))
        }
    }

    @Test func aSwipeLeftOpenNeverAnswersTheNextQuestion() async throws {
        for at in ["1", nil] {
            let w = try await World(Self.asks(at))
            defer { w.rig.stop() }
            let first = try #require(w.shown)
            // Answered at the computer, and the same words asked again, while the swipe is open.
            w.hears(Self.works("Running"))
            w.hears(Self.asks(at == nil ? nil : "2"))
            #expect(await w.act(.enter, first) == .fresh(.changed))
            #expect(await w.act(.interrupt, first) == .fresh(.changed))
            #expect(w.typed.isEmpty)
            w.server.flush()
            // The new report makes another row, so the open swipe goes with the old one.
            let next = try #require(w.shown)
            let key = AgentKey(sessionID: "session:1", windowID: "window:1", blockID: Self.block)
            #expect(ReportedAgent(key: key, report: next).id != ReportedAgent(key: key, report: first).id)
            #expect(await w.act(.enter, next) == .fresh(.sent))
            #expect(w.typed == ["\r"])
        }
    }

    /// An installer at a password, in a pane whose shell has the title of its folder, `pi`: an Esc
    /// would be typed into the password.
    @Test func aTitleAloneNeverPicksInterruptsKey() async throws {
        for title in ["pi", "qwen"] {
            for state in ["blocked", "working"] {
                let w = try await World(["id": "x", "app": "installer", "state": state, "msg": "Password:"])
                defer { w.rig.stop() }
                w.front("apt", title: title)
                let key = try #require(w.server.currentAgentKeys().first { $0.blockID == Self.block })
                #expect(key.kind?.rawValue == title)
                #expect(AgentInterrupt.key(for: key.provenKind, working: state == "working") == "\u{03}", "the row offers it")
                #expect(await w.act(.interrupt, try #require(w.shown)) == .fresh(.sent))
                #expect(w.typed == ["\u{03}"], "\(title) \(state)")
            }
        }
        // The program in front does pick it.
        let w = try await World(["id": "x", "app": "installer", "state": "blocked"])
        defer { w.rig.stop() }
        w.front("pi", title: "zsh")
        #expect(await w.act(.interrupt, try #require(w.shown)) == .fresh(.sent))
        #expect(w.typed == ["\u{1b}"])
    }

    @Test func anAgentWhoseRecordHasNoIDIsAnsweredOnceForTheReportShown() async throws {
        func asks(_ at: String) -> JSONObject { ["app": "claude", "state": "blocked", "msg": "Run it?", "updated_at": at] }
        let w = try await World(asks("1"))
        defer { w.rig.stop() }
        let shown = try #require(w.shown)
        // The same words asked again, which the phone has not heard.
        w.rig.setStatus(Self.block, [asks("2")])
        #expect(await w.act(.enter, shown) == .fresh(.changed))
        #expect(w.typed.isEmpty)
        w.rig.setStatus(Self.block, [asks("1")])
        #expect(await w.act(.enter, try #require(w.server.newestReport(Self.block))) == .fresh(.sent))
        #expect(w.typed == ["\r"])
    }

    @Test func aQuestionTheServerHasAndThePhoneHasNotHeardIsNotAnswered() async throws {
        let w = try await World(Self.asks("1"))
        defer { w.rig.stop() }
        let shown = try #require(w.shown)
        w.rig.setStatus(Self.block, [Self.asks("2")])
        #expect(await w.act(.enter, shown) == .fresh(.changed))
        #expect(w.typed.isEmpty)
    }

    @Test func aWorkingAgentsWordsMayChange() async throws {
        let w = try await World(Self.works("Reading"))
        defer { w.rig.stop() }
        let first = try #require(w.shown)
        w.hears(Self.works("Writing"))
        #expect(await w.act(.interrupt, first) == .fresh(.sent))
        #expect(w.typed == ["\u{1b}"])
    }

    /// A server of its own, with no key sent before: the hold after a key would refuse too.
    @Test func aWorkingAgentsRunMayNotChange() async throws {
        let w = try await World(Self.works("Reading"))
        defer { w.rig.stop() }
        let first = try #require(w.shown)
        // It asked, was answered and works again, all before the row drew any of it.
        w.hears(Self.asks("1"))
        w.hears(Self.works("Reading"))
        var now = try #require(w.server.newestReport(Self.block))
        #expect(now != first)
        #expect(await w.act(.interrupt, first) == .fresh(.changed))
        #expect(w.typed.isEmpty)
        // The run alone tells them apart, and the new one can be interrupted.
        w.server.flush()
        #expect(w.shown == now)
        #expect(await w.act(.interrupt, now) == .fresh(.sent))
        now.run = first.run
        #expect(now == first)
    }

    /// No event came: only the actions' own reads saw the agent stop working and start again.
    @Test func aRunThatAnActionSawEndStaysOver() async throws {
        for between in [[Self.asks("1")], []] as [[JSONObject]] {
            let w = try await World(Self.works("Reading"))
            defer { w.rig.stop() }
            let first = try #require(w.shown)
            w.rig.setStatus(Self.block, between)
            #expect(await w.act(.interrupt, first) == .fresh(.changed))
            w.rig.setStatus(Self.block, [Self.works("Reading")])
            #expect(await w.act(.interrupt, first) == .fresh(.changed))
            #expect(w.typed.isEmpty)
            #expect(await w.act(.interrupt, try #require(w.shown)) == .fresh(.sent))
        }
    }

    /// Two records wait at once: the one the row shows is the one its buttons answer.
    @Test func theRowShowsTheRecordItActsOn() async throws {
        for n in 0..<20 {
            var m = BlockMeta()
            for id in ["b\(n)", "a\(n)"] { m.statuses[id] = ProgramStatus(["id": id, "state": "blocked", "msg": "\(id)?"]) }
            let report = try #require(AgentReport(m, run: .init()))
            let shown = try #require(m.topStatus)
            #expect(m.statuses[report.record] == shown)
            #expect(report.fp == ActionGuard.fingerprint(state: "blocked", kind: nil, message: shown.text))
        }
    }

    @Test func aPaneThatIsGoneLeavesNothingAndComesBackAsAnotherRun() async throws {
        let w = try await World(Self.works("Reading"))
        defer { w.rig.stop() }
        let first = try #require(w.shown)
        func resync() async {
            let loads = w.rig.fake.count("client.keymap")
            w.server.scheduleResync(after: 0)
            await w.rig.settle(keymapLoads: loads + 1)
        }
        w.rig.setSessions(["session:2"])
        await resync()
        #expect(!w.server.reports.ids.contains(Self.block))
        #expect(await w.act(.interrupt, first) == .fresh(.changed))
        w.rig.setSessions(["session:1", "session:2"])
        await resync()
        let back = try #require(w.shown)
        #expect(back.run.seen != first.run.seen)
        #expect(await w.act(.interrupt, first) == .fresh(.changed))
        #expect(w.typed.isEmpty)
    }

    @Test func newsBetweenTheReadAndTheWriteStopsTheWrite() async throws {
        for (record, news) in [(Self.asks("1"), Self.asks("2")), (Self.works("Reading"), Self.asks("1"))] {
            let w = try await World(record)
            defer { w.rig.stop() }
            let channel = w.channel(try #require(w.shown))
            #expect(await channel.statuses(session: "session:1", block: Self.block)?.isEmpty == false)
            w.hears(news)
            #expect(await channel.write("\u{1b}", session: "session:1", block: Self.block, within: 60) { true } == .refused)
            #expect(w.typed.isEmpty)
        }
    }

    /// The app locks while the pane is read: what was tapped before that is not typed after it.
    @Test func aLockEndsWhatHasntLeft() async throws {
        for locks in [false, true] {
            let world = AppLockTests.World()
            let lock = AppLock(on: true, parts: world.parts)
            lock.unlock()
            await world.question()
            world.answer(.passed)
            await world.settle()
            #expect(lock.state == .open)
            let w = try await World(Self.asks("1"), lock: lock)
            defer { w.rig.stop() }
            let shown = try #require(w.shown)
            let status = GlanceActionsTests.status
            w.rig.fake.onRequest { r in
                guard r.method == status else { return nil }
                DispatchQueue.main.sync { MainActor.assumeIsolated { AppLockTests.away(lock, world, locks ? 60 : 59) } }
                return .result(["records": [AgentRowActionTests.asks("1")]])
            }
            await w.rig.model.act(.enter, on: AgentKey(sessionID: "session:1", windowID: "window:1", blockID: Self.block), showing: shown, server: w.server)
            #expect(w.typed == (locks ? [] : ["\r"]) && lock.locks == (locks ? 1 : 0))
        }
    }

    @Test func nothingIsTypedAcrossAReconnectOrWhileStatesMayBeOld() async throws {
        let w = try await World(Self.works("Reading"))
        defer { w.rig.stop() }
        let shown = try #require(w.shown)
        #expect(await w.act(.interrupt, shown, serial: w.server.connectionSerial - 1) == .fresh(.unreachable))
        // As a gap in the events, a reconnect and a trip to the background do.
        w.server.agentsWentStale()
        #expect(w.shown != shown)
        #expect(await w.act(.interrupt, try #require(w.shown)) == .fresh(.unreachable))
        w.server.agentsWereRead()
        #expect(await w.act(.interrupt, shown) == .fresh(.changed))
        #expect(w.typed.isEmpty)
        w.server.stop()
        #expect(await w.act(.interrupt, shown) == .fresh(.unreachable))
        #expect(w.typed.isEmpty)
    }

    @Test func aPaneOnScreenTypesOnlyThroughItsStreamAndNotBehindItsFence() async throws {
        let w = try await World(Self.asks("1"))
        defer { w.rig.stop() }
        let shown = try #require(w.shown)
        w.onScreen = true
        #expect(await w.act(.enter, shown) == .fresh(.unreachable))
        // No data socket here, so the stream stays behind its fence until the test lowers it.
        let stream = TerminalStream(control: w.server.control, sessionID: "session:1", blockID: Self.block)
        stream.start()
        defer { stream.stop() }
        #expect(stream.isFenced)
        #expect(await w.act(.enter, shown) == .fresh(.unreachable))
        #expect(w.typed.isEmpty)
        // Nobody sees this fence, and its screen may be behind all the same.
        stream.fence.reset()
        stream.fence.raise(exact: true, quietly: true)
        #expect(!stream.isFenced)
        #expect(await w.act(.enter, shown) == .fresh(.unreachable))
        #expect(w.typed.isEmpty)
        stream.fence.reset()
        #expect(await w.act(.enter, shown) == .fresh(.sent))
        #expect(w.typed == ["\r"])
    }

    @Test func aTestLaunchTypesOnlyIntoItsSessionAlsoAfterThePaneMoved() async throws {
        let w = try await World(Self.asks("1"))
        defer { w.rig.stop() }
        let shown = try #require(w.shown)
        w.only = "zz-test"
        #expect(await w.act(.enter, shown) == .fresh(.changed))
        // The pane's tab goes to the other session: the label there decides.
        let label = try #require(w.server.sessions.first { $0.id == "session:1" }?.label)
        w.only = label
        let moved = w.server.views.removeValue(forKey: "session:1")!
        w.server.views["session:2"]?.windows += moved.windows
        #expect(await w.act(.enter, shown) == .fresh(.changed))
        #expect(w.typed.isEmpty)
    }

    @Test func aReportNeedsARecordAndAnAgentThatWaitsOrWorks() {
        func report(_ record: JSONObject, exited: Bool = false) -> AgentReport? {
            var m = BlockMeta()
            m.statuses = [record.str("id") ?? "": ProgramStatus(record)]
            m.exited = exited
            return AgentReport(m, run: .init())
        }
        #expect(report(Self.asks("1"))?.waits == true && report(Self.works("x"))?.waits == false)
        #expect(report(Self.works("x")) == report(Self.works("y")))
        // A record without an id: a wait is named by its report, and nothing names work.
        #expect(report(["state": "blocked", "msg": "Password:"]) == nil)
        #expect(report(["state": "blocked", "msg": "Password:", "updated_at": "1"])?.at == "1")
        #expect(report(["state": "working", "updated_at": "1"]) == nil)
        #expect(report(["id": "claude", "state": "done"]) == nil)
        #expect(report(Self.asks("1"), exited: true) == nil)
    }

    @Test func whatIsSaidWhenNothingWasTyped() {
        func said(_ a: GlanceActions.Answer, connected: Bool = true) -> String? { AgentRowGuard.notice(a, connected: connected, computer: "Desk") }
        #expect(said(.fresh(.sent)) == nil)
        #expect(said(.fresh(.changed)) == "Not sent. The agent has moved on.")
        #expect(said(.answered) == "Not sent again. This agent got a key a moment ago.")
        #expect(said(.fresh(.unreachable), connected: false) == "Not sent. Can't reach Desk.")
        #expect(said(.fresh(.unreachable)) == Messages.stillReconnecting)
        #expect(said(.fresh(.unconfirmed)) == "Couldn't confirm. Check the pane.")
    }
}
