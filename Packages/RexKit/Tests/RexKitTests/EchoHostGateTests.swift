import XCTest
@testable import RexKit

/// The pane's main-thread gate: where a typed key may be a guess at all.
final class EchoHostGateTests: XCTestCase {
    private let shell = EchoHostConditions(foreground: "-zsh")

    func testAKeyAtAShellIsAGuess() {
        XCTAssertEqual(EchoHostGate.admit(.char(0x61), at: shell.place), .char(0x61))
        XCTAssertEqual(EchoHostGate.admit(.backspace, at: shell.place), .backspace)
        for name in ["zsh", "/bin/bash", "fish", "sh", "ssh", "-bash"] {
            XCTAssertEqual(EchoHostConditions(foreground: name).place, .prompt, name)
        }
    }

    func testEveryConditionOfThePaneMakesAKeyABoundary() {
        var cases: [(String, EchoHostConditions)] = []
        var c = shell; c.fenced = true; cases.append(("the fence is up", c))
        c = shell; c.composing = true; cases.append(("the keyboard is composing", c))
        c = shell; c.selecting = true; cases.append(("a selection is up", c))
        c = shell; c.finding = true; cases.append(("find is open", c))
        c = shell; c.scrolledBack = true; cases.append(("the view is in the history", c))
        c = shell; c.agent = .claude; cases.append(("an agent runs in the pane", c))
        for name in ["vim", "claude", "node", "python3", "less", "top", "", "sleep"] {
            cases.append(("\(name) is in front", EchoHostConditions(foreground: name)))
        }
        cases.append(("the foreground is unknown", EchoHostConditions(foreground: nil)))
        for (what, conditions) in cases {
            XCTAssertNil(conditions.place, what)
            XCTAssertEqual(EchoHostGate.admit(.char(0x61), at: conditions.place), .boundary(newLine: false), what)
            XCTAssertEqual(EchoHostGate.admit(.backspace, at: conditions.place), .boundary(newLine: false), what)
        }
    }

    func testABoundaryPassesAsItIs() {
        for conditions in [shell, EchoHostConditions(agent: .claude, agentInFront: true, foreground: "claude")] {
            for kind in [EchoInputKind.boundary(newLine: true, isReturn: true), .focus] { XCTAssertEqual(EchoHostGate.admit(kind, at: conditions.place), kind) }
            XCTAssertEqual(EchoHostGate.admit(.boundary(newLine: false), at: conditions.place), .boundary(newLine: false))
        }
    }

    func testAKeyIsAGuessInTheFieldOfAnAgentInFrontWhoseFieldIsKnown() {
        for agent in AgentKind.allCases {
            let known = agent == .claude || agent == .codex
            let front = EchoHostConditions(agent: agent, agentInFront: true, foreground: "node")
            XCTAssertEqual(front.place, known ? .field(agent) : nil, "\(agent)")
            var c = front; c.agentInFront = false
            XCTAssertNil(c.place, "\(agent) is not in front")
            c = front; c.fenced = true
            XCTAssertNil(c.place, "\(agent) behind the fence")
        }
    }

    func testAnEditIsAGuessOnlyInAnAgentsField() {
        let edit = EchoInputKind.edit(backspaces: 2, text: Array("he".utf8))
        XCTAssertEqual(EchoHostGate.admit(edit, at: .field(.codex)), edit)
        XCTAssertEqual(EchoHostGate.admit(edit, at: .prompt), .boundary(newLine: false))
        XCTAssertEqual(EchoHostGate.admit(edit, at: nil), .boundary(newLine: false))
    }

    func testOnlyWhatTheKeyboardTypedIsAnEdit() {
        func edit(_ s: String) -> EchoInputKind { EchoInputClassifier.classify(edit: Array(s.utf8)) }
        XCTAssertEqual(edit("\u{7f}\u{7f}he"), .edit(backspaces: 2, text: Array("he".utf8)))
        XCTAssertEqual(edit("a"), .char(0x61), "one key is a key")
        XCTAssertEqual(edit("\u{7f}"), .backspace)
        for other in ["\u{1b}[D\u{7f}a", "a\u{7f}b", "é", "ab\r", "\u{1b}[200~ab\u{1b}[201~", String(repeating: "a", count: 65)] {
            guard case .boundary = edit(other) else { return XCTFail(other) }
        }
        XCTAssertEqual(edit("ab\r"), .boundary(newLine: true))
        XCTAssertEqual(edit("a\rb"), .boundary(newLine: true))
        XCTAssertEqual(EchoInputClassifier.classify(Array("\u{7f}\u{7f}he".utf8)), .boundary(newLine: false), "a paste of the same bytes")
    }
}
