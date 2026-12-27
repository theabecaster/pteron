import Testing
@testable import Pteron

struct AgentGuessTests {
    private func place(_ block: String, session: String = "s9", tab: String? = nil, _ folder: String? = nil) -> AgentGuess.Place {
        .init(block: block, session: session, tab: tab ?? "t-\(block)", folder: folder)
    }

    private func order(_ agents: [AgentGuess.Place], port: AgentGuess.Place, recent: [String] = []) -> [String] {
        AgentGuess.order(agents, port: port, recent: recent).map(\.block)
    }

    @Test func thePortsOwnPaneThenTheNearestFolder() {
        let port = place("p", session: "s1", tab: "t1", "/w/app/web")
        let agents = [place("far", "/other"), place("above", "/w"), place("tab", session: "s1", tab: "t1", "/x"), place("under", "/w/app/web/src"),
                      place("same", "/w/app/web"), place("p", session: "s1", tab: "t1", "/w/app/web")]
        #expect(order(agents, port: port) == ["p", "same", "under", "above", "tab", "far"])
    }

    @Test func thenItsTabItsSessionAndTheTabShownLast() {
        let port = place("p", session: "s1", tab: "t1")
        let agents = [place("a"), place("old"), place("new"), place("session", session: "s1"), place("tab", session: "s1", tab: "t1")]
        #expect(order(agents, port: port, recent: ["t-new", "t-old"]) == ["tab", "session", "new", "old", "a"])
    }

    @Test func nothingKnownKeepsTheSidebarsOrder() {
        #expect(order([place("c"), place("a"), place("b")], port: place("p", "/w")) == ["c", "a", "b"])
        #expect(order([], port: place("p")).isEmpty)
    }

    @Test func aFolderOfAlikeNameIsAnother() {
        #expect(AgentGuess.steps("/w/app", "/w/app2") == nil)
        #expect(AgentGuess.steps("/w/app/", "/w/app") == 0)
        #expect(AgentGuess.steps("/w", "/w/a/b") == 2)
        #expect(AgentGuess.steps(nil, "/w") == nil && AgentGuess.steps("", "/w") == nil)
    }
}
