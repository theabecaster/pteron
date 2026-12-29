import Foundation
import RexKit
import Testing
@testable import Pteron

/// When the answer to a close question may still close what it asked about (`CloseQuestion`).
@MainActor
@Suite struct CloseQuestionTests {
    private typealias Facts = CloseQuestion.Facts

    /// Session "work" with panes a and b, asked about on connection 3.
    private let asked = CloseQuestion(session: "s", target: .session, serial: 3,
                                      facts: .init(words: .session(name: "work"), panes: ["a", "b"]))

    @Test func anUnchangedQuestionHolds() {
        #expect(asked.refusal(now: asked.facts, serial: 3, read: true) == nil)
    }

    /// Dropped and back: refused even though everything reads the same.
    @Test func aReconnectEndsIt() {
        #expect(asked.refusal(now: asked.facts, serial: 4, read: true) == .dropped)
        #expect(asked.refusal(now: asked.facts, serial: 4, read: false) == .dropped)
        #expect(asked.refusal(now: asked.facts, serial: 3, read: false) == .unread)
    }

    @Test func aSessionThatIsGoneOrHoldsMoreEndsIt() {
        #expect(asked.refusal(now: nil, serial: 3, read: true) == .changed)
        #expect(asked.refusal(now: Facts(words: .session(name: "work"), panes: ["a", "b", "c"]), serial: 3, read: true) == .changed)
        #expect(asked.refusal(now: Facts(words: .session(name: "play"), panes: ["a", "b"]), serial: 3, read: true) == .changed)
        // "Every tab in it closes" is as true with one pane fewer.
        #expect(asked.refusal(now: Facts(words: .session(name: "work"), panes: ["a"]), serial: 3, read: true) == nil)
    }

    /// The facts as a computer's own state gives them.
    @Test func onlyWhatTheWordsSayCounts() throws {
        let defaults = try #require(UserDefaults(suiteName: "close-question-\(UUID().uuidString)"))
        let model = AppModel(prefs: Prefs(defaults: defaults), connect: false)
        let s = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                 prefs: model.prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        func show(_ tabs: [(id: String, title: String, panes: [String])]) {
            s.views["s"] = SessionView(["revision": 1, "session_id": "s", "label": "work", "windows": tabs.map { t -> JSONObject in
                ["window_id": t.id, "label": t.title, "layers": [["kind": "tiled", "blocks": t.panes.map { p -> JSONObject in
                    ["block_id": p, "creator_name": "com.superlogical.terminal"]
                }] as JSONObject]]
            }])
        }
        s.sessions = [SessionEntry(id: "s", label: "work")]
        show([("one", "one", ["a", "b"]), ("two", "two", ["c"])])
        s.phase = .online
        s.synced = true
        s.agentsWereRead()
        func holds(_ q: CloseQuestion) -> Bool { s.closeRefusal(q) == nil }

        let session = s.closeQuestion("s", .session, says: .session(name: "work"))
        let tab = s.closeQuestion("s", .tab("one"), says: .tab(CloseTabAsk(panes: 2, agent: false)))
        let others = s.closeQuestion("s", .tabs(["two"], keeping: "one"), says: .several(1, agent: false))
        let panes = s.closeQuestion("s", .panes(["b"], keeping: "a", tab: "one"), says: .several(1, agent: false))
        let all = [session, tab, others, panes]
        #expect(all.allSatisfy(holds))

        // Other titles, another order.
        show([("two", "logs", ["c"]), ("one", "build", ["a", "b"])])
        #expect(all.allSatisfy(holds))

        // An agent starts in the first tab, in the pane that closes. Close Session speaks of none.
        var agent = BlockMeta()
        agent.statuses = ["claude": ProgramStatus(["id": "claude", "app": "claude", "state": "working"])]
        // Its event counts before the screen shows it.
        s.pendingMeta["b"] = agent
        #expect(holds(session) && holds(others))
        #expect(!holds(tab) && !holds(panes))
        // Its state is not in the words.
        let pane = s.closeQuestion("s", .pane("b"), says: .several(1, agent: true))
        agent.statuses = ["claude": ProgramStatus(["id": "claude", "app": "claude", "state": "blocked"])]
        s.meta["b"] = agent
        #expect(holds(pane))

        // It ended, and the screen still shows it: the app would ask, and this question is untrue.
        s.pendingMeta["b"] = BlockMeta()
        #expect(s.holdsAgent("b") && !holds(pane))
        s.pendingMeta["b"] = nil
        #expect(holds(pane))

        // The tab that stays left the session and is only kept on screen.
        s.leaving["one"] = LeavingTab(window: try #require(s.views["s"]?.window("one")), session: "s", index: 0)
        #expect(s.closeRefusal(others) == .changed)
        s.leaving = [:]
        #expect(holds(others))

        // A tab on its way into the session would close with it; one on its way out isn't there.
        let one = try #require(s.views["s"]?.window("one"))
        s.transfers["new"] = TabTransfer(window: one, from: "other", to: "s", index: 0, focus: false, token: 1)
        #expect(!holds(session) && holds(pane))
        s.transfers = ["one": TabTransfer(window: one, from: "s", to: "other", index: 0, focus: false, token: 2)]
        #expect(holds(session) && !holds(pane))
        s.transfers = [:]

        // The first tab closes: it was to stay, or to close.
        show([("two", "logs", ["c"])])
        #expect(holds(session))
        #expect(!holds(tab) && !holds(others) && !holds(panes) && !holds(pane))

        // The layout can't be read, or the whole session: what is known decides.
        s.refreshView("s")
        #expect(holds(session))
        s.views["s"] = nil
        #expect(holds(session))
        s.sessions = []
        #expect(s.closeRefusal(session) == .changed)
    }
}
