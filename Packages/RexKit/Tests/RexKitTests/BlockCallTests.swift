import Foundation
import Testing
import XCTest
@testable import RexKit

/// Which panes are drawn as terminals, and how a terminal method reaches each.
struct DrawsAsTerminalTests {
    private func block(_ creator: String?, _ flavor: String = "", ui: Any? = nil) -> BlockInfo {
        var o: JSONObject = ["block_id": "b", "flavor": flavor]
        if let creator { o["creator_name"] = creator }
        if let ui { o["ui"] = ui }
        return BlockInfo(o)
    }

    @Test func aShellIsATerminalOnEveryServer() {
        for says in [false, true] {
            #expect(block("com.superlogical.terminal", "com.superlogical.terminal.shell").drawsAsTerminal(serverSaysUI: says))
            #expect(block("com.superlogical.terminal", ui: ["terminal"]).drawsAsTerminal(serverSaysUI: says))
            #expect(block(nil).drawsAsTerminal(serverSaysUI: says), "a server that names no creator")
        }
        #expect(block(nil).isShell && !block(nil).isTerminal)
    }

    /// Below revision 47 no block has `ui`: Rex's own viewer and browser are known by flavor.
    @Test func beforeUIRexsOwnPanesAreKnownByFlavor() {
        let viewer = block("com.superlogical.viewer", "com.superlogical.viewer.file")
        let browser = block("com.superlogical.fs", "com.superlogical.fs.browser")
        #expect(viewer.drawsAsTerminal(serverSaysUI: false) && browser.drawsAsTerminal(serverSaysUI: false))
        #expect(!viewer.isShell && !browser.isShell && !viewer.isTerminal)
        for (creator, flavor) in [("com.superlogical.onboarding", "com.superlogical.onboarding.onboarding"),
                                  ("com.superlogical.fs", "com.superlogical.fs.fs"), ("example.demo", "example.demo.counter")] {
            #expect(!block(creator, flavor).drawsAsTerminal(serverSaysUI: false), "\(flavor)")
        }
    }

    @Test func uiDecidesWhereTheServerSendsIt() {
        #expect(block("example.demo", "example.demo.counter", ui: ["terminal"]).drawsAsTerminal(serverSaysUI: true))
        #expect(block("example.demo", ui: ["canvas", "terminal"]).drawsAsTerminal(serverSaysUI: true), "an unknown kind is skipped")
        #expect(!block("example.demo", ui: ["canvas"]).drawsAsTerminal(serverSaysUI: true))
        #expect(!block("com.superlogical.viewer", "com.superlogical.viewer.file", ui: ["canvas"]).drawsAsTerminal(serverSaysUI: true))
        // Missing, null and empty all mean that the block presents nothing.
        for none in [nil, NSNull(), [String]()] as [Any?] {
            #expect(!block("com.superlogical.viewer", "com.superlogical.viewer.file", ui: none).drawsAsTerminal(serverSaysUI: true))
            #expect(!block("com.superlogical.onboarding", ui: none).drawsAsTerminal(serverSaysUI: true))
        }
    }

    @Test func anotherCreatorsPaneRunsNoAgent() {
        var m = BlockMeta()
        m.foreground = "claude"
        #expect(m.agentKind == .claude)
        m.isShell = false
        #expect(m.agentKind == nil)
    }

    @Test func terminalMethodsGoByShortNameToOtherCreators() {
        for creator in ["", "com.superlogical.terminal"] {
            let r = BlockCall.request("com.superlogical.terminal.size", creator: creator, session: "s", block: "b", args: [:])
            #expect(r.method == "com.superlogical.terminal.size")
            #expect(Set(r.payload.keys) == ["session_id", "block_id", "args"])
        }
        let r = BlockCall.request("com.superlogical.terminal.write", creator: "com.superlogical.viewer", session: "s", block: "b",
                                  args: ["data": "j"])
        #expect(r.method == "block.method")
        #expect(r.payload.str("method") == "write" && r.payload.str("session_id") == "s" && r.payload.str("block_id") == "b")
        #expect(r.payload.obj("args")?.str("data") == "j")
        let own = BlockCall.request("com.superlogical.fs.upload_begin", creator: "com.superlogical.fs", session: "s", block: "b", args: [:])
        #expect(own.method == "com.superlogical.fs.upload_begin", "not a terminal method")
    }

    /// The field that makes a close undoable: refused below 20, `undoable` to 32, seconds from 33.
    @Test func undoFieldsFollowTheRevision() {
        for r in [0, 13, 19] { #expect(RexAPI.undoFields(revision: r).isEmpty) }
        for r in [20, 24, 31, 32] {
            #expect(RexAPI.undoFields(revision: r).bool("undoable") == true && RexAPI.undoFields(revision: r).count == 1)
        }
        for r in [33, 46, 47, 65] {
            #expect(RexAPI.undoFields(revision: r).int("undoable_for_secs") == 60 && RexAPI.undoFields(revision: r).count == 1)
        }
    }
}

/// Which calls can answer at length: a ping waits longer beside them.
struct LongCallTests {
    @Test(arguments: ["session.bootstrap", "session.attach", "session.list", "session.view", "block_creator.list", "client.keymap",
                      "com.superlogical.terminal.format", "com.superlogical.terminal.blob_read", "com.superlogical.terminal.list_dir"])
    func byName(_ method: String) { #expect(BlockCall.answersAtLength(method, nil)) }

    @Test(arguments: ["com.superlogical.terminal.write", "com.superlogical.terminal.resize", "session.focus_window", "data.connect",
                      "client.list", "format", "example.demo.format", "block.method", "client.perform"])
    func notByName(_ method: String) { #expect(!BlockCall.answersAtLength(method, [:])) }

    @Test func byWhatTheRequestCarries() {
        for (method, isLong) in [("format", true), ("blob_read", true), ("list_dir", true), ("write", false)] {
            let r = BlockCall.request(BlockCall.prefix + method, creator: "example.demo", session: "s", block: "b", args: [:])
            #expect(r.method == "block.method")
            #expect(BlockCall.answersAtLength(r.method, r.payload) == isLong, "\(method)")
        }
        for (action, isLong) in [("git_changes", true), ("git_diff", true), ("last_answer", true), ("client.url.open", false)] {
            #expect(BlockCall.answersAtLength("client.perform", ["action": action]) == isLong, "\(action)")
        }
    }
}

/// A file viewer's stream: everything it asks of the pane goes through `block.method`.
@MainActor
final class ViewerStreamTests: XCTestCase {
    func testAViewersStreamNeverNamesATerminalMethod() async {
        let link = FakeLink()
        let (s, _) = makeStream(link: link, sink: StreamSnapshotHandoffTests.Sink(), creator: "com.superlogical.viewer")
        // The text fallback: the size and the screen are read, then the stream opens.
        link.replies["block.method"] = ["columns": 80, "rows": 24, "content": "hi"]
        s.snapshotRestoreFailed(of: s.snapshotSerial)
        s.start()
        // Live is not enough: a key typed before the fence is down, at a pane that shows nothing
        // yet, is dropped, and `send` still returns true.
        let ready = await eventually { s.isLive && !s.isFenced }
        XCTAssertTrue(ready)
        XCTAssertTrue(s.send(text: "j"))
        let typed = await eventually { link.methods.count == 4 }
        XCTAssertTrue(typed)
        XCTAssertTrue(s.send(report: Array("\u{1b}[<65;1;1M".utf8), left: {}))
        let reported = await eventually { link.methods.count == 5 }
        XCTAssertTrue(reported)
        XCTAssertTrue(s.sendOnce(text: "\r", ended: { _ in }))
        let sentOnce = await eventually { link.methods.count == 6 }
        XCTAssertTrue(sentOnce)
        XCTAssertEqual(link.methods, ["block.method", "block.method", "data.connect", "block.method", "block.method", "block.method"])
        XCTAssertEqual(link.calls.compactMap { $0.payload.str("method") }, ["size", "format", "write", "write", "write"])
        s.stop()
    }
}
