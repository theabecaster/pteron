import RexKit
import Testing
@testable import Pteron

/// A session's top agent state from its agents (`SessionState`), and its words.
struct SessionStateTests {
    private func key(_ session: String, _ block: String, _ state: String?, why: String? = nil,
                     kind: AgentKind? = .claude) -> AgentKey {
        AgentKey(sessionID: session, windowID: "w-\(block)", blockID: block, kind: kind, state: state, why: why)
    }

    @Test func theTopStateIsTheMostUrgent() {
        let states = SessionState.bySession([
            key("a", "1", "done"), key("a", "2", "working"), key("a", "3", "error"),
            key("b", "4", "done"), key("b", "5", "blocked", why: "question"),
            key("c", "6", "idle"),
        ])
        #expect(states["a"] == SessionState(top: "error", waiting: 0, why: nil))
        #expect(states["b"] == SessionState(top: "blocked", waiting: 1, why: "question"))
        #expect(states["c"]?.top == "idle")
        // A session without an agent isn't listed: its row shows nothing.
        #expect(states["d"] == nil)
    }

    @Test func waitingCountsEveryBlockedAgent() {
        let states = SessionState.bySession([
            key("a", "1", "blocked", why: "permission"), key("a", "2", "working"), key("a", "3", "blocked", why: "permission"),
        ])
        #expect(states["a"] == SessionState(top: "blocked", waiting: 2, why: "permission"))
    }

    @Test(arguments: [
        ("permission", "Needs your permission", "needs your permission"),
        ("question", "Has a question", "has a question"),
        ("auth", "Needs your password", "needs your password"),
    ])
    func oneWaitingAgentSaysWhatItWaitsFor(why: String, words: String, spoken: String) {
        let s = SessionState.bySession([key("a", "1", "blocked", why: why)])["a"]
        #expect(s?.words == words)
        #expect(s?.spoken == spoken)
    }

    @Test func anUnknownOrMissingReasonIsWaitingForYou() {
        for why in [nil, "telepathy"] {
            let s = SessionState.bySession([key("a", "1", "blocked", why: why)])["a"]
            #expect(s?.words == "Waiting for you")
            #expect(s?.spoken == "waiting for you")
        }
    }

    @Test func twoWaitingAgentsAreCounted() {
        let s = SessionState.bySession([key("a", "1", "blocked", why: "question"), key("a", "2", "blocked", why: "question")])["a"]
        #expect(s?.words == "2 waiting")
        #expect(s?.spoken == "2 agents waiting")
    }

    @Test func differingReasonsShareNone() {
        let s = SessionState.bySession([key("a", "1", "blocked", why: "question"), key("a", "2", "blocked", why: "permission"),
                                        key("a", "3", "blocked", why: "question")])["a"]
        #expect(s?.why == nil && s?.waiting == 3)
        // A reason and none differ too.
        let t = SessionState.bySession([key("a", "1", "blocked", why: nil), key("a", "2", "blocked", why: "permission")])["a"]
        #expect(t?.why == nil)
        let u = SessionState.bySession([key("a", "1", "blocked", why: "permission"), key("a", "2", "blocked", why: nil)])["a"]
        #expect(u?.why == nil)
    }

    @Test func theOtherStatesWords() {
        #expect(SessionState(top: "error").words == "Error")
        #expect(SessionState(top: "working").words == "Working")
        #expect(SessionState(top: "done").words == "Done")
        #expect(SessionState(top: "working").spoken == "working")
    }

    @Test func idleUnknownAndNoneSayNothing() {
        #expect(SessionState(top: "idle").words == nil)
        #expect(SessionState(top: nil).words == nil)
        #expect(SessionState(top: nil).spoken == nil)
        // A state the app doesn't know never ranks, so it isn't the top.
        let s = SessionState.bySession([key("a", "1", "paused")])["a"]
        #expect(s?.top == nil && s?.words == nil)
        #expect(SessionState.bySession([key("a", "1", "paused"), key("a", "2", "idle")])["a"]?.top == "idle")
    }

    /// A pane that reports a status without being a known agent counts, as Rex's reporting
    /// process does.
    @Test func aReporterWithoutAnAgentKindCounts() {
        let s = SessionState.bySession([key("a", "1", "working", kind: nil)])["a"]
        #expect(s?.top == "working" && s?.words == "Working")
    }
}
