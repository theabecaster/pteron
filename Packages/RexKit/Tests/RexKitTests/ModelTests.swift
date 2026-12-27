import CoreGraphics
import Foundation
import Testing
@testable import RexKit

private func json(_ s: String) -> JSONObject { JSONCodec.decode(s)! }

/// Two panes side by side; the right one split top and bottom.
private var nestedLayout: JSONObject { json("""
{"rect": [0, 0, 1, 1], "split": {"split_id": "s1", "direction": "horizontal", "ratio": 0.6,
  "before": {"block_id": "A", "rect": [0, 0, 0.6, 1]},
  "after": {"rect": [0.6, 0, 0.4, 1], "split": {"split_id": "s2", "direction": "vertical", "ratio": 0.5,
    "before": {"block_id": "B", "rect": [0.6, 0, 0.4, 0.5]},
    "after": {"block_id": "C", "rect": [0.6, 0.5, 0.4, 0.5]}}}}}
""") }

struct LayoutTests {
    @Test func parsesNestedSplitsInReadingOrder() throws {
        let node = try #require(LayoutNode.parse(nestedLayout))
        #expect(node.leaves.map(\.id) == ["A", "B", "C"])
        #expect(node.leaves[2].rect == CGRect(x: 0.6, y: 0.5, width: 0.4, height: 0.5))
    }

    @Test func splitsNameTheBlocksBesideEachDivider() throws {
        let splits = try #require(LayoutNode.parse(nestedLayout)).splits
        #expect(splits.map(\.id) == ["s1", "s2"])
        #expect(splits[0].beforeFirst == "A" && splits[0].afterFirst == "B")
        #expect(splits[1].direction == "vertical")
        #expect(splits[1].beforeFirst == "B" && splits[1].afterFirst == "C")
        #expect(splits[0].ratio == 0.6)
    }

    @Test func badRectFallsBackToUnit() {
        #expect(LayoutNode.rect([1, 2]) == CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(LayoutNode.rect(nil) == CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    @Test func splitMissingASideIsNil() {
        #expect(LayoutNode.parse(json(#"{"split": {"before": {"block_id": "A"}}}"#)) == nil)
        #expect(LayoutNode.parse(nil) == nil)
    }
}

struct SessionTests {
    @Test func orderedBlockIDsAppendFloatingBlocks() {
        let w = WindowInfo(json("""
        {"window_id": "w1", "label": "api", "layers": [
          {"layer_id": "t", "kind": "tiled", "layout": {"block_id": "A"},
           "blocks": [{"block_id": "A", "creator_name": "com.superlogical.terminal"}]},
          {"layer_id": "f", "kind": "floating", "blocks": [{"block_id": "F"}]}]}
        """))
        #expect(w.orderedBlockIDs == ["A", "F"])
        #expect(w.block("A")?.isTerminal == true)
        #expect(w.block("F")?.isTerminal == false)
    }

    /// A tiled pane under three floats: the back one minimized, the middle one normal with two
    /// panes, the front one with no usable bounds.
    private var floatsWindow: WindowInfo { WindowInfo(json("""
    {"window_id": "w1", "layers": [
      {"layer_id": "t", "kind": "tiled", "bounds": [0, 0, 1, 1], "layout": {"block_id": "A", "rect": [0, 0, 1, 1]},
       "blocks": [{"block_id": "A"}]},
      {"layer_id": "m", "kind": "floating", "state": "minimized", "bounds": [0.1, 0.1, 0.3, 0.3],
       "layout": {"block_id": "M", "rect": [0.1, 0.1, 0.3, 0.3]}, "blocks": [{"block_id": "M"}]},
      {"layer_id": "f", "kind": "floating", "bounds": [0.3, 0.2, 0.5, 0.6],
       "layout": {"rect": [0.3, 0.2, 0.5, 0.6], "split": {"split_id": "s", "direction": "vertical", "ratio": 0.5,
         "before": {"block_id": "F1", "rect": [0.3, 0.2, 0.5, 0.3]}, "after": {"block_id": "F2", "rect": [0.3, 0.5, 0.5, 0.3]}}},
       "blocks": [{"block_id": "F1"}, {"block_id": "F2"}]},
      {"layer_id": "x", "kind": "floating", "bounds": [0.5, 0.5],
       "layout": {"block_id": "X", "rect": [0.5, 0.5, 0.2, 0.2]}, "blocks": [{"block_id": "X"}]}]}
    """)) }

    @Test func floatingLayersSplitIntoDrawnAndMinimized() {
        let w = floatsWindow
        #expect(w.tiled?.id == "t")
        #expect(w.floating.map(\.id) == ["m", "f", "x"])
        #expect(w.visibleFloating.map(\.id) == ["f"], "minimized and unplaced layers aren't drawn")
        #expect(w.minimizedFloating.map(\.id) == ["m"])
        #expect(w.layers[2].isFloating && !w.layers[0].isFloating)
        #expect(!w.layers[3].hasBounds)
        #expect(w.isMinimized("M") && !w.isMinimized("F1") && !w.isMinimized("A"))
        #expect(w.isHidden("M") && w.isHidden("X") && !w.isHidden("F2") && !w.isHidden("A"))
        #expect(w.floatingLayer(of: "F2")?.id == "f")
        #expect(w.floatingLayer(of: "A") == nil)
    }

    @Test func pageBlockIDsLeaveOutMinimizedAndPutTheFrontFloatFirst() {
        #expect(floatsWindow.pageBlockIDs == ["A", "F1", "F2"])
        #expect(floatsWindow.orderedBlockIDs == ["A", "M", "F1", "F2", "X"], "orderedBlockIDs doesn't change")
        // Two normal floats: front first.
        let w = WindowInfo(json("""
        {"window_id": "w", "layers": [
          {"layer_id": "t", "kind": "tiled", "layout": {"block_id": "A", "rect": [0, 0, 1, 1]}, "blocks": [{"block_id": "A"}]},
          {"layer_id": "back", "kind": "floating", "bounds": [0, 0, 0.5, 0.5], "layout": {"block_id": "B", "rect": [0, 0, 0.5, 0.5]}, "blocks": [{"block_id": "B"}]},
          {"layer_id": "front", "kind": "floating", "bounds": [0.5, 0.5, 0.5, 0.5], "layout": {"block_id": "C", "rect": [0.5, 0.5, 0.5, 0.5]}, "blocks": [{"block_id": "C"}]}]}
        """))
        #expect(w.pageBlockIDs == ["A", "C", "B"])
        // Split in two for a narrow window, where the floats aren't pages: the same order.
        #expect(w.tiledPageIDs == ["A"] && w.floatPageIDs == ["C", "B"])
        #expect(floatsWindow.tiledPageIDs + floatsWindow.floatPageIDs == floatsWindow.pageBlockIDs)
        // No floating layer: the same as orderedBlockIDs.
        let plain = WindowInfo(json(#"{"window_id": "p", "layers": [{"layer_id": "t", "kind": "tiled", "layout": {"rect": [0, 0, 1, 1], "split": {"direction": "horizontal", "ratio": 0.5, "before": {"block_id": "A", "rect": [0, 0, 0.5, 1]}, "after": {"block_id": "B", "rect": [0.5, 0, 0.5, 1]}}}, "blocks": [{"block_id": "A"}, {"block_id": "B"}]}]}"#))
        #expect(plain.pageBlockIDs == plain.orderedBlockIDs)
        #expect(plain.tiledPageIDs == ["A", "B"] && plain.floatPageIDs.isEmpty)
        #expect(plain.floating.isEmpty && plain.visibleFloating.isEmpty)
    }

    @Test func aLayerWithoutAnIDKeepsOneWhenTheOrderChanges() {
        let a = #"{"kind": "floating", "layer_id": null, "bounds": [0, 0, 0.5, 0.5], "layout": {"block_id": "B", "rect": [0, 0, 0.5, 0.5]}, "blocks": [{"block_id": "B"}]}"#
        let b = #"{"kind": "floating", "bounds": [0.5, 0.5, 0.5, 0.5], "layout": {"block_id": "C", "rect": [0.5, 0.5, 0.5, 0.5]}, "blocks": [{"block_id": "C"}]}"#
        let tiled = #"{"kind": "tiled", "layout": {"block_id": "A", "rect": [0, 0, 1, 1]}, "blocks": [{"block_id": "A"}]}"#
        let one = WindowInfo(json(#"{"window_id": "w", "layers": [\#(tiled), \#(a), \#(b)]}"#))
        let two = WindowInfo(json(#"{"window_id": "w", "layers": [\#(tiled), \#(b), \#(a)]}"#))
        #expect(one.floating.map(\.id) == ["layer:B", "layer:C"])
        #expect(two.floating.map(\.id) == ["layer:C", "layer:B"])
        #expect(LayerInfo(json(#"{"kind": "floating"}"#)).id == "layer:empty")
    }

    @Test func anUnknownKindFloatsAndAnUnknownStateIsNormal() {
        let w = WindowInfo(json("""
        {"window_id": "w", "layers": [
          {"layer_id": "t", "kind": "tiled", "layout": {"block_id": "A", "rect": [0, 0, 1, 1]}, "blocks": [{"block_id": "A"}]},
          {"layer_id": "p", "kind": "popover", "state": "shaded", "bounds": [0.2, 0.2, 0.4, 0.4],
           "layout": {"block_id": "P", "rect": [0.2, 0.2, 0.4, 0.4]}, "blocks": [{"block_id": "P"}], "future": 1}]}
        """))
        #expect(w.visibleFloating.map(\.id) == ["p"])
        #expect(w.pageBlockIDs == ["A", "P"])
    }

    @Test func noLayersMeansNoFloats() {
        let w = WindowInfo(json(#"{"window_id": "w"}"#))
        #expect(w.tiled == nil && w.floating.isEmpty && w.pageBlockIDs.isEmpty)
    }

    @Test func activeWindowFallsBackToFirst() {
        let v = SessionView(json(#"{"revision": 3, "session_id": "s", "active_window_id": "gone", "windows": [{"window_id": "w1"}, {"window_id": "w2", "layers": [{"blocks": [{"block_id": "B"}]}]}]}"#))
        #expect(v.revision == 3)
        #expect(v.activeWindow?.id == "w1")
        #expect(v.windowContaining(block: "B")?.id == "w2")
        #expect(v.window(nil) == nil)
    }
}

struct StatusTests {
    private func status(_ state: String, app: String? = nil) -> ProgramStatus {
        var o: JSONObject = ["state": state]
        if let app { o["app"] = app }
        return ProgramStatus(o)
    }

    @Test func topStatusIsTheMostUrgent() {
        var m = BlockMeta()
        m.statuses = ["a": status("done"), "b": status("blocked"), "c": status("working"), "d": status("error")]
        #expect(m.topStatus?.state == "blocked")
        m.statuses["b"] = nil
        #expect(m.topStatus?.state == "error")
        m.statuses["d"] = nil
        #expect(m.topStatus?.state == "working")
    }

    @Test func rankOrdersTheStates() {
        #expect(["blocked", "error", "working", "done", "idle"].map { ProgramStatus.rank($0) } == [5, 4, 3, 2, 1])
        #expect(ProgramStatus.rank("paused") == 0)
        #expect(ProgramStatus.rank(nil) == 0)
    }

    private func blocked(_ why: String?) -> ProgramStatus {
        var o: JSONObject = ["state": "blocked"]
        if let why { o["kind"] = why }
        return ProgramStatus(o)
    }

    @Test func waitingWhyIsTheReasonEveryBlockedRecordShares() {
        var m = BlockMeta()
        #expect(m.waitingWhy == nil)
        m.statuses = ["a": blocked("permission"), "b": status("working")]
        #expect(m.waitingWhy == "permission")
        m.statuses["c"] = blocked("permission")
        #expect(m.waitingWhy == "permission")
        // Two reporters that wait for different things: neither is picked.
        m.statuses["c"] = blocked("question")
        #expect(m.waitingWhy == nil)
        // One goes: the other's reason.
        m.statuses["a"] = nil
        #expect(m.waitingWhy == "question")
        // A blocked record that names no reason leaves none shared.
        m.statuses["d"] = blocked(nil)
        #expect(m.waitingWhy == nil)
        m.statuses = ["d": blocked(nil)]
        #expect(m.waitingWhy == nil)
    }

    private func asked(_ at: String?, state: String = "blocked") -> ProgramStatus {
        var o: JSONObject = ["state": state, "kind": "permission", "msg": "Run it?"]
        if let at { o["updated_at"] = at }
        return ProgramStatus(o)
    }

    /// Who reported is kept for a result only: a working agent that repeats itself redraws nothing.
    @Test func aResultNamesTheProcessThatReportedIt() {
        func status(_ state: String, _ owner: Any?) -> ProgramStatus {
            var o: JSONObject = ["state": state]
            o["owner"] = owner
            return ProgramStatus(o)
        }
        let owner: JSONObject = ["pid": 71, "name": "claude"]
        #expect(status("done", owner).owner == .init(pid: 71, name: "claude") && status("error", owner).owner?.pid == 71)
        #expect(status("working", owner).owner?.pid == 71 && status("blocked", owner).owner?.pid == 71)
        for bad in [nil, ["pid": 71] as JSONObject, ["name": "claude"] as JSONObject, ["pid": 71, "name": ""] as JSONObject] as [JSONObject?] {
            #expect(status("done", bad).owner == nil)
        }
    }

    @Test func aBlockedRecordNamesItsReportAsTheServerWroteIt() {
        // Rex for Windows writes the computer's offset: the text is kept and never read as a time.
        #expect(asked("2026-12-06T03:41:07.5165894-05:00").reportedAt == "2026-12-06T03:41:07.5165894-05:00")
        #expect(asked(nil).reportedAt == nil && asked("").reportedAt == nil)
        #expect(asked("1") != asked("2"))
        // A working agent that repeats itself is still the same status, and redraws nothing.
        #expect(asked("1", state: "working").reportedAt == nil)
        #expect(asked("1", state: "working") == asked("2", state: "working"))
        #expect(asked("1", state: "idle").reportedAt == nil)
    }

    @Test func aResultNamesItsReportAndKnowsItsRepeat() {
        for state in ["done", "error"] {
            let first = asked("1", state: state), again = asked("2", state: state)
            #expect(first.reportedAt == "1")
            #expect(asked(nil, state: state).reportedAt == nil)
            #expect(again != first && again.repeats(first))
            #expect(!ProgramStatus(["state": state, "msg": "Other words", "updated_at": "2"]).repeats(first))
        }
        #expect(!asked("2", state: "error").repeats(asked("1", state: "done")))
        // A wait said twice is two waits (`aBlockedRecordNamesItsReportAsTheServerWroteIt`).
        #expect(!asked("2").repeats(asked("1")) && !asked("2", state: "working").repeats(asked("1", state: "working")))
    }

    @Test func waitingWhyIsNilWhenTheTopIsntBlocked() {
        var m = BlockMeta()
        m.statuses = ["a": ProgramStatus(["state": "error", "kind": "permission"]), "b": status("working")]
        #expect(m.topStatus?.state == "error")
        #expect(m.waitingWhy == nil)
    }

    @Test func effectiveAppWins() {
        let s = ProgramStatus(["state": "working", "app": "node", "effective_app": "claude", "kind": "question"])
        #expect(s.app == "claude")
        #expect(s.waitingFor == "question")
    }

    /// An agent the app has no name for counts too, by the status it reports; a program doesn't.
    @Test func anAgentOfAnyKindIsAnAgent() {
        var m = BlockMeta()
        m.foreground = "vim"
        #expect(!m.hasAgent)
        m.statuses = ["x": status("blocked", app: "Agent")]
        #expect(m.agentKind == nil && m.hasAgent)
        m.statuses = [:]
        m.foreground = "codex"
        #expect(m.hasAgent)
    }

    /// Of two records of one rank the same one shows every time, whatever order they came in.
    @Test func topStatusOfEqualRecordsIsTheLowestIDs() {
        for n in 0..<20 {
            var m = BlockMeta()
            for id in ["b\(n)", "a\(n)", "c\(n)"] { m.statuses[id] = ProgramStatus(["state": "blocked", "msg": id]) }
            #expect(m.topRecord?.id == "a\(n)" && m.topStatus?.text == "a\(n)")
        }
    }

    @Test func interruptIsOneKeyThatKeepsTheAgentOpen() {
        for working in [true, false] {
            for kind in [AgentKind.claude, .codex, .gemini, .cursor, .pi] {
                #expect(AgentInterrupt.key(for: kind, working: working) == "\u{1b}")
            }
            for kind in [AgentKind.aider, nil] { #expect(AgentInterrupt.key(for: kind, working: working) == "\u{03}") }
        }
        // The first two want Esc twice while they work, and the second could land on something else.
        // Qwen Code has no key that always stops it and never quits it.
        for kind in [AgentKind.opencode, .amp, .qwen] {
            #expect(AgentInterrupt.key(for: kind, working: false) == "\u{1b}")
            #expect(AgentInterrupt.key(for: kind, working: true) == nil)
        }
    }

    @Test func agentKindFromStatusThenProcessThenTitle() {
        var m = BlockMeta()
        m.title = "Gemini - api"
        #expect(m.agentKind == .gemini)
        m.foreground = "codex"
        #expect(m.agentKind == .codex)
        m.statuses = ["x": status("working", app: "claude")]
        #expect(m.agentKind == .claude)
    }

    /// A folder, a user or a script may be called `pi`: that title proves nothing about the pane.
    /// The other agents' names are their own, and over ssh the title is all there is.
    @Test(arguments: [("pi", "pi", AgentKind.pi), ("qwen --continue", "qwen", .qwen)])
    func aCommonNameInATitleProvesNoAgent(title: String, program: String, kind: AgentKind) {
        var m = BlockMeta()
        m.title = title
        for front in [nil, "zsh", "ssh", "apt"] {
            m.foreground = front
            #expect(m.agentKind == kind && m.provenKind == nil)
            m.statuses = ["x": status("blocked", app: "installer")]
            #expect(m.provenKind == nil)
            m.statuses = ["x": status("blocked", app: program)]
            #expect(m.provenKind == kind)
            m.statuses = [:]
        }
        m.foreground = program
        #expect(m.provenKind == kind)
        m.isShell = false
        #expect(m.provenKind == nil)
        for (title, kind) in [("Claude Code", AgentKind.claude), ("codex", .codex), ("amp --resume", .amp), ("aider", .aider)] {
            var m = BlockMeta()
            m.title = title
            m.foreground = "ssh"
            #expect(m.provenKind == kind)
        }
    }

    @Test(arguments: [
        ("claude", AgentKind.claude), ("claude-code", .claude), ("codex", .codex), ("gemini", .gemini),
        ("gemini.js", .gemini), ("gemini-cli", .gemini), ("opencode", .opencode), ("amp", .amp),
        ("aider", .aider), ("cursor-agent", .cursor), ("pi", .pi), ("pi.exe", .pi), ("pi-coding-agent", .pi),
        ("qwen", .qwen), ("qwen-code", .qwen),
    ])
    func programsByTheirWholeName(name: String, kind: AgentKind) {
        #expect(AgentKind.fromProgram(name) == kind)
    }

    @Test(arguments: [
        ("claude-code", AgentKind.claude), ("Claude Code", .claude), ("codex", .codex), ("gemini-cli", .gemini),
        ("opencode", .opencode), ("cursor-agent", .cursor), ("pi", .pi), ("qwen-code", .qwen),
    ])
    func appsAsAgentsNameThemselves(app: String, kind: AgentKind) {
        #expect(AgentKind.fromApp(app) == kind)
    }

    @Test(arguments: ["pi-hole", "pi hole", "pip", "raspi", "qwen-server", "installer"])
    func appsThatOnlyBeginLikeAnAgent(app: String) {
        #expect(AgentKind.fromApp(app) == nil)
    }

    @Test func namesPeopleRead() {
        #expect(AgentKind.fromApp("pi")?.displayName == "Pi")
        #expect(AgentKind.fromApp("qwen-code")?.displayName == "Qwen Code")
        #expect(AgentKind.fromApp("claude-code")?.displayName == "Claude")
    }

    @Test(arguments: [
        ("Claude Code", AgentKind.claude), ("Claude Code — fix tests", .claude), ("✳ Claude Code", .claude),
        ("✶ Fix the tests", .claude), ("⠋ Claude Code", .claude), ("OpenCode", .opencode), ("Gemini - api", .gemini),
        ("Gemini CLI", .gemini),
    ])
    func titlesInTheAgentsOwnFormats(title: String, kind: AgentKind) {
        #expect(AgentKind.fromTitle(title) == kind)
    }

    /// A shell titles the pane with the command it runs; over ssh that title is all there is.
    @Test(arguments: [
        ("claude", AgentKind.claude), ("claude --resume", .claude), ("codex", .codex), ("codex resume --last", .codex),
        ("amp --resume", .amp), ("aider --model sonnet", .aider), ("aider", .aider), ("gemini", .gemini),
        ("opencode", .opencode), ("cursor-agent", .cursor), ("pi --continue", .pi), ("qwen", .qwen),
    ])
    func commandLinesThatRunAnAgent(title: String, kind: AgentKind) {
        #expect(AgentKind.fromTitle(title) == kind)
    }

    @Test(arguments: ["sample", "campaign", "cursor", "zsh", "", "claude-notes", "codex-fork", "amp-config", "index.js",
                      "pi.py", "pi.js", "qwen.py", "pip", "pi-hole"])
    func programsThatOnlyContainAnAgentsName(name: String) {
        #expect(AgentKind.fromProgram(name) == nil)
    }

    @Test(arguments: [
        "theabecaster@mac:~/claude-notes", "~/code/codex-fork", "/private/tmp/claude-501/scratchpad", "vim claude.md",
        "clear; cursor-agent", "Sleep command test", "⠙ theabecaster", "⠙ build tools", "notes about Claude Code",
        "vim CLAUDE.md", "vim claude.md", "cat codex.log", "Codex review notes", "Claude's plan", "claude-notes",
        "~/.local/bin/claude", "/usr/local/bin/codex --resume", "", "pi@raspberrypi: ~/code", "python pi.py", "Pi day",
    ])
    func titlesThatAreNotAnAgentsOwn(title: String) {
        #expect(AgentKind.fromTitle(title) == nil)
    }
}

struct AddressTests {
    @Test(arguments: [
        ("https://mac.tail.ts.net", "wss://mac.tail.ts.net"),
        ("  https://mac.tail.ts.net/some/path?x=1 ", "wss://mac.tail.ts.net"),
        ("http://localhost:8080", "ws://localhost:8080"),
        ("wss://host", "wss://host"),
    ])
    func webSocketBase(address: String, expected: String) {
        #expect(RexControl.webSocketBase(for: address)?.absoluteString == expected)
    }

    @Test(arguments: ["", "mac.tail.ts.net", "ftp://host", "https://", "not a url"])
    func rejectsBadAddresses(address: String) {
        #expect(RexControl.webSocketBase(for: address) == nil)
    }
}

/// A window's zoom in both shapes: one zoom up to revision 20, a tiled and a floating one from
/// revision 21 (`tiled_zoomed_block_id`).
struct ZoomShapeTests {
    /// Tiled panes T1 and T2, and a float with F.
    private func window(_ zoom: [String: String]) -> WindowInfo {
        var o: JSONObject = [
            "window_id": "w", "label": "tab",
            "layers": [
                ["kind": "tiled", "layer_id": "t", "bounds": [0, 0, 1, 1],
                 "blocks": [["block_id": "T1"], ["block_id": "T2"]],
                 "layout": ["rect": [0, 0, 1, 1], "split": [
                     "split_id": "s", "direction": "horizontal", "ratio": 0.5,
                     "before": ["block_id": "T1", "rect": [0, 0, 0.5, 1]],
                     "after": ["block_id": "T2", "rect": [0.5, 0, 0.5, 1]]] as JSONObject] as JSONObject] as JSONObject,
                ["kind": "floating", "layer_id": "f", "bounds": [0.2, 0.2, 0.5, 0.5], "blocks": [["block_id": "F"]],
                 "layout": ["rect": [0.2, 0.2, 0.5, 0.5], "block_id": "F"] as JSONObject] as JSONObject,
            ],
        ]
        for (k, v) in zoom { o[k] = v }
        return WindowInfo(o)
    }

    @Test func revision20OneZoomCoversTheWindow() {
        let tiled = window(["zoomed_block_id": "T1"])
        #expect(!tiled.zoomsApart)
        #expect(tiled.tiledZoomedBlockID == "T1")
        #expect(tiled.floatZoomedBlockID == nil)
        #expect(tiled.zoomCoveringWindow == "T1", "drawn over the floats, as before")
        #expect(tiled.tiledZoomUnderFloats == nil)
        let float = window(["zoomed_block_id": "F"])
        #expect(float.floatZoomedBlockID == "F")
        #expect(float.tiledZoomedBlockID == nil)
        #expect(float.zoomCoveringWindow == "F")
        #expect(!window([:]).isZoomed)
    }

    @Test func revision21TheTiledZoomStaysBehindTheFloats() {
        // Focus on the zoomed tiled pane: both fields name it.
        let focused = window(["zoomed_block_id": "T1", "tiled_zoomed_block_id": "T1"])
        #expect(focused.zoomsApart)
        #expect(focused.tiledZoomUnderFloats == "T1")
        #expect(focused.zoomCoveringWindow == nil)
        // Focus moved to the float: the tiled zoom stays, behind it.
        let behind = window(["tiled_zoomed_block_id": "T1"])
        #expect(behind.tiledZoomUnderFloats == "T1")
        #expect(behind.zoomCoveringWindow == nil)
        #expect(behind.isZoomed)
        // The float zoomed too: it covers the window, the tiled zoom waits under it.
        let both = window(["zoomed_block_id": "F", "tiled_zoomed_block_id": "T1"])
        #expect(both.zoomCoveringWindow == "F")
        #expect(both.tiledZoomedBlockID == "T1")
        // Only the float zoomed: the same at either revision.
        let float = window(["zoomed_block_id": "F"])
        #expect(float.zoomCoveringWindow == "F")
        #expect(float.tiledZoomUnderFloats == nil)
    }
}
