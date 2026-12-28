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

/// A key bound for one type of block (`block_type`, from revision 69) belongs to that block's panes, not
/// to every pane. Below 69 the action's creator says the same.
@MainActor
struct BlockTypeBindingTests {
    private let rename = "com.superlogical.fs.rename"
    private let n = KeyInput.Press(usage: 17, flags: [], characters: "n", charactersIgnoringModifiers: "n")

    private func store(_ bindings: [JSONObject]) -> KeymapStore {
        let s = KeymapStore(control: RexControl(address: "", client: ClientInfo(name: "test", version: "0", label: "test")))
        s.apply(KeymapStore.bindings(in: ["bindings": bindings]))
        return s
    }

    private let browser = "com.superlogical.fs"
    private let shell = "com.superlogical.terminal"

    private func runs(_ s: KeymapStore, _ press: KeyInput.Press, in creator: String) -> String? {
        s.resolve(press: press, in: creator)?.0.action
    }

    @Test func aKeyForOneBlockTypeIsTakenOnlyInItsPanes() {
        let s = store([["keys": ["n"], "action": rename, "block_type": browser]])
        #expect(runs(s, n, in: browser) == rename)
        for other in [shell, "", "com.superlogical.viewer", "com.example.zz"] { #expect(runs(s, n, in: other) == nil, "\(other)") }
        #expect(s.resolve(press: n) == nil, "with no pane it is no key")
    }

    /// Rex marks its own terminal's actions too, and spells their keys with `super`: the person's
    /// Clear Terminal key stays, in shells.
    @Test func aKeyForShellsStaysInShells() throws {
        let clear = "com.superlogical.terminal.clear"
        let s = store([["keys": ["super+k"], "action": clear, "block_type": shell],
                       ["keys": ["cmd+k"], "action": "session.switch"]])
        let k = KeyInput.Press(usage: 14, flags: .command, characters: "k", charactersIgnoringModifiers: "k")
        #expect(runs(s, k, in: shell) == clear)
        #expect(runs(s, k, in: "") == clear, "a server that names no creator has shells only")
        #expect(runs(s, k, in: browser) == "session.switch")
        #expect(KeyLabel.for(action: clear, in: s) == "⌘K")
        #expect(KeyLabel.for(action: "session.switch", in: s) == nil)
        #expect(KeyLabel.for(action: "session.switch", in: s, creator: browser) == "⌘K")
        #expect(!AppShortcuts.list(s.bindings()).contains { $0.command == .goTo(.sessions) }, "the menu leaves a shell its key")
    }

    /// A server below 69 marks nothing. Its creator list says whose method the action is.
    @Test func belowTheMarkTheActionsCreatorDecides() {
        let s = store([["keys": ["n"], "action": rename], ["keys": ["n"], "action": "client.tab.new"], ["keys": ["m"], "action": "ask"]])
        #expect(runs(s, n, in: shell) == rename, "no list yet: as the server says")
        let before = s.generation
        s.know(CreatorCatalog(creators: [CreatorInfo(name: browser), CreatorInfo(name: shell)]))
        #expect(s.generation > before, "a pane's kept key commands are made again")
        #expect(runs(s, n, in: shell) == "client.tab.new")
        #expect(runs(s, n, in: browser) == rename)
        let m = KeyInput.Press(usage: 16, flags: [], characters: "m", charactersIgnoringModifiers: "m")
        #expect(runs(s, m, in: shell) == "ask" && runs(s, m, in: browser) == "ask")
        s.know(CreatorCatalog(creators: [CreatorInfo(name: shell)]))
        #expect(runs(s, n, in: shell) == rename, "an action of no listed creator stays the server's to judge")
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
        // The tab moves and the floating-window minimizes resolve where the server can, New
        // Window where a window can open beside this one.
        for b in KeyDefaults.resolved {
            #expect(AppAction.resolve(b.action, b.args, panes: PaneSupport(revision: 18, windows: true)) != nil, "\(b.chord.spelling) → \(b.action)")
        }
    }
}

private extension Optional where Wrapped == AppAction {
    func isCommand(_ c: RexCommand) -> Bool {
        if case .command(let x)? = self { return x == c }
        return false
    }
}
