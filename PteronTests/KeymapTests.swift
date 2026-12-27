import Testing
import RexKit
@testable import Pteron

struct KeyChordTests {
    @Test(arguments: [
        ("cmd+d", "cmd+d"),
        ("shift+cmd+d", "shift+cmd+d"),
        ("Cmd+Shift+D", "shift+cmd+d"),
        ("command+return", "cmd+enter"),
        ("ctrl+esc", "ctrl+escape"),
        ("opt+PgUp", "alt+pageup"),
        ("cmd+[Digit1]", "cmd+[Digit1]"),
        ("ctrl+shift+tab", "shift+ctrl+tab"),
        ("cmd++", "cmd++"),
    ])
    func parsesAndRespells(input: String, spelling: String) throws {
        let c = try #require(KeyChord(spelling: input))
        #expect(c.spelling == spelling)
    }

    @Test(arguments: ["", "  ", "hyper+k", "cmd+"])
    func rejectsBadSpellings(input: String) {
        #expect(KeyChord(spelling: input) == nil)
    }

    @Test func physicalKeysKeepTheirCase() throws {
        let c = try #require(KeyChord(spelling: "cmd+[KeyA]"))
        #expect(c.isPhysical)
        #expect(c.key == "[KeyA]")
    }

    /// Rex ignores case in a binding: Shift is always written out.
    @Test func aCapitalLetterIsTheSameKeyAsTheSmallOne() throws {
        let small = try #require(KeyChord(spelling: "g"))
        #expect(KeyChord(spelling: "G") == small)
        #expect(KeyChord(spelling: "shift+g") != small)
    }
}

/// A key bound for one type of block (`block_type`) belongs to that block's panes, not to every pane.
@MainActor
struct BlockTypeBindingTests {
    private let rename = "com.superlogical.fs.rename"
    private let n = KeyInput.Press(usage: 17, flags: [], characters: "n", charactersIgnoringModifiers: "n")

    private func store(_ bindings: [JSONObject]) -> KeymapStore {
        let s = KeymapStore(control: RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test")))
        s.apply(KeymapStore.bindings(in: ["bindings": bindings]))
        return s
    }

    @Test func aKeyForOneBlockTypeStaysWithTheTerminal() {
        let s = store([["keys": ["n"], "action": rename, "block_type": "com.superlogical.fs"]])
        #expect(s.bindings.isEmpty)
        #expect(s.resolve(press: n) == nil)
    }

    @Test func itDoesNotHideAnotherBindingOnTheSameKey() {
        let s = store([["keys": ["n"], "action": rename, "block_type": "com.superlogical.fs"],
                       ["keys": ["n"], "action": "client.tab.new"]])
        #expect(s.resolve(press: n)?.0.action == "client.tab.new")
    }

    @Test func withoutABlockTypeTheKeyRunsItsAction() {
        let bindings: [JSONObject] = [["keys": ["n"], "action": rename], ["keys": ["n"], "action": rename, "block_type": ""]]
        for binding in bindings {
            guard case .server(let name, _)? = store([binding]).resolve(press: n)?.1 else {
                Issue.record("expected a server action")
                continue
            }
            #expect(name == rename)
        }
    }
}

@MainActor
struct AppActionTests {
    @Test func tabAndPaneActions() {
        #expect(AppAction.resolve("client.tab.new", nil).isCommand(.newTab))
        #expect(AppAction.resolve("client.tab.goto", ["index": 3]).isCommand(.goToTab(3)))
        #expect(AppAction.resolve("pane.split", ["direction": "down"]).isCommand(.splitDown))
        #expect(AppAction.resolve("pane.focus", ["direction": "left"]).isCommand(.previousPane))
    }

    @Test func unsupportedClientActionsFallThrough() {
        // Rex's own client actions the app doesn't have; the key goes to the next binding or the terminal.
        #expect(AppAction.resolve("client.find", nil) == nil)
        #expect(AppAction.resolve("pane.move", ["direction": "left"]) == nil)
        #expect(AppAction.resolve("client.tab.goto", nil) == nil)
    }

    @Test func otherActionsRunOnTheServer() {
        guard case .server(let name, _)? = AppAction.resolve("com.superlogical.terminal.clear", nil) else {
            Issue.record("expected a server action")
            return
        }
        #expect(name == "com.superlogical.terminal.clear")
    }

    @Test func sendKeyParsesTheChord() {
        guard case .sendKey(let c)? = AppAction.resolve("pane.send_key", ["key": "ctrl+u"]) else {
            Issue.record("expected sendKey")
            return
        }
        #expect(c.spelling == "ctrl+u")
    }

    @Test func everyDefaultBindingParsesAndResolves() {
        #expect(KeyDefaults.resolved.count == KeyDefaults.layer.count)
        // The tab moves and the floating-window minimizes resolve where the server can.
        for b in KeyDefaults.resolved {
            #expect(AppAction.resolve(b.action, b.args, panes: PaneSupport(revision: 18)) != nil, "\(b.chord.spelling) → \(b.action)")
        }
    }
}

private extension Optional where Wrapped == AppAction {
    func isCommand(_ c: RexCommand) -> Bool {
        if case .command(let x)? = self { return x == c }
        return false
    }
}
