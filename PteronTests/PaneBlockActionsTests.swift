@testable import RexKit
import SwiftUI
import UIKit
import XCTest
@testable import Pteron

/// What a pane that isn't a shell can do, from the creator list to the call, and the copy it
/// makes on the way back.
@MainActor
final class PaneBlockActionsTests: XCTestCase {
    private static let browser = "com.superlogical.fs"

    private static func titled(_ title: String, _ category: String) -> JSONObject {
        ["action": ["title": title, "description": "About \(title).", "category": category] as JSONObject]
    }

    private static func creators(down: Bool = false) -> JSONObject {
        var rename = titled("Rename", "File")
        rename["input_schema"] = ["required": ["name"]] as JSONObject
        var fs: JSONObject = ["name": browser, "host_id": "host-a", "flavors": [["flavor": "\(browser).browser"]], "api": [
            "events": JSONObject(),
            "methods": ["copy_path": titled("Copy Path", "File"), "parent": titled("Open Parent", "Browse"),
                        "close": titled("Close", "File"), "rename": rename] as JSONObject,
        ] as JSONObject]
        if down { fs["availability"] = ["state": "unavailable"] as JSONObject }
        let shell: JSONObject = ["name": ServerEventsTests.terminal, "host_id": "host-a", "api": ["methods": ["clear": titled("Clear", "Edit")]] as JSONObject]
        return ["creators": [fs, shell]]
    }

    private func makeRig(server: Int = 69, down: Bool = false) async throws -> ServerEventsTests.Rig {
        let rig = try await ServerEventsTests.Rig(revision: 69, serverRevision: server, creators: .result(Self.creators(down: down)))
        rig.setOther(["block_id": "block:f", "creator_name": Self.browser, "flavor": "\(Self.browser).browser",
                      "host_id": "host-a", "label": "files", "ui": ["terminal"]])
        await rig.connect()
        return rig
    }

    private func titles(_ rig: ServerEventsTests.Rig, _ block: String) -> [String] {
        rig.server.blockActions(rig.server.blockInfo(session: "session:1", block: block)).map(\.title)
    }

    func testOnlyAPaneThatIsNoShellHasThem() async throws {
        let rig = try await makeRig()
        XCTAssertEqual(titles(rig, "block:f"), ["Open Parent", "Copy Path"])
        XCTAssertEqual(titles(rig, "block:1a"), [], "a shell keeps its own rows")
        XCTAssertEqual(titles(rig, "block:none"), [])
        rig.stop()
        let asks = try await makeRig(server: 75)
        XCTAssertEqual(titles(asks, "block:f"), ["Open Parent", "Copy Path", "Rename"])
        asks.stop()
        let down = try await makeRig(down: true)
        XCTAssertEqual(titles(down, "block:f"), [])
        down.stop()
    }

    func testTheMenuIsByCategory() async throws {
        let rig = try await makeRig()
        let a = PaneBlockActions(server: rig.server, sessionID: "session:1", blockID: "block:f") { _ in }
        let sections = a.menu().children.compactMap { $0 as? UIMenu }
        XCTAssertEqual(sections.map(\.title), ["Browse", "File"])
        XCTAssertEqual(sections.last?.children.map(\.title), ["Copy Path"])
        XCTAssertEqual((sections.last?.children.first as? UIAction)?.subtitle, "About Copy Path.")
        rig.stop()
    }

    func testALongListIsCutAndOneCategoryHasNoHeader() throws {
        let methods = Dictionary(uniqueKeysWithValues: (0..<200).map { ("m\($0)", Self.titled("Action \($0)", "Same") as Any) })
        let c = CreatorCatalog(["creators": [["name": "com.example.note", "api": ["methods": methods] as JSONObject] as JSONObject]])
        let s = PaneBlockActions.sections(c.actions(creator: "com.example.note", host: nil, asks: true))
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s.first?.actions.count, PaneBlockActions.most)
    }

    // MARK: Real panes

    /// Two file browsers side by side as the app builds them, the first one active. Too small to
    /// lay out, so no stream starts and nothing holds input back.
    @MainActor
    private final class Panes {
        let rig: ServerEventsTests.Rig
        let pool: TerminalHostPool
        let window: UIWindow
        var copied: [String] = []

        init(_ rig: ServerEventsTests.Rig) async {
            self.rig = rig
            UserDefaults.standard.set("none", forKey: "focus")
            let model = rig.model
            model.servers = [rig.server]
            pool = model.pool
            let panes = HStack {
                ForEach(["block:f", "block:g"], id: \.self) {
                    PaneView(server: rig.server, sessionID: "session:1", blockID: $0, active: $0 == "block:f", onFocus: {})
                        .frame(width: 10, height: 10)
                }
            }
            window = Hosted.window(panes.environment(model).environment(model.front).environment(model.prefs).environment(pool))
            _ = await eventually { self.pool.host(for: self.key("block:f"))?.isActive == true && self.pool.host(for: self.key("block:g"))?.window != nil }
            for b in ["block:f", "block:g"] {
                host(b).appActiveChanged(true)
                host(b).term.core.clipboard.setSink { [weak self] in self?.copied.append("\(b) \($0)") }
            }
        }

        func key(_ block: String) -> TerminalHostPool.Key { .init(server: rig.server.id, session: "session:1", block: block) }
        func host(_ block: String) -> TerminalHost { pool.host(for: key(block))! }

        /// Taps a row of the key bar's Actions menu: the handler UIKit would call.
        func pick(_ title: String, in block: String) throws {
            let menu = try XCTUnwrap(host(block).keyBar.actionsMenu?())
            let rows = menu.children.compactMap { $0 as? UIMenu }.flatMap(\.children).compactMap { $0 as? UIAction }
            UIControl().sendAction(try XCTUnwrap(rows.first { $0.title == title }))
        }

        func stop() {
            UserDefaults.standard.removeObject(forKey: "focus")
            for b in ["block:f", "block:g"] { pool.host(for: key(b))?.evict() }
            window.isHidden = true
            window.rootViewController = nil
            rig.stop()
        }
    }

    private func makePanes() async throws -> Panes {
        let rig = try await ServerEventsTests.Rig(revision: 69, serverRevision: 69, creators: .result(Self.creators()))
        for b in ["block:f", "block:g"] {
            rig.setOther(["block_id": b, "creator_name": Self.browser, "flavor": "\(Self.browser).browser",
                          "host_id": "host-a", "label": "files", "ui": ["terminal"]])
        }
        // Without an answer it is an error, and an action that failed copies nothing.
        rig.fake.reply("client.action", [:])
        await rig.connect()
        let panes = await Panes(rig)
        rig.fake.forget()
        return panes
    }

    /// From a tap in one of two panes to the call: that pane's id, once, and no `args`, so nothing
    /// acts on the Mac's selection.
    func testAPickInTheMenuRunsOnItsOwnPane() async throws {
        let panes = try await makePanes()
        for (n, (block, title, method)) in [("block:g", "Copy Path", "copy_path"), ("block:f", "Open Parent", "parent")].enumerated() {
            try panes.pick(title, in: block)
            let ran = await eventually { panes.rig.fake.count("client.action") == n + 1 }
            XCTAssertTrue(ran, title)
            let call = panes.rig.fake.calls("client.action").last
            XCTAssertEqual(call?.str("action"), "\(Self.browser).\(method)")
            XCTAssertEqual(call?.str("block_id"), block)
            XCTAssertEqual(call?.str("session_id"), "session:1")
            XCTAssertEqual(call?.str("origin"), "palette")
            XCTAssertNil(call?["args"])
        }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(panes.rig.fake.count("client.action"), 2)
        panes.stop()
    }

    /// Its tab goes to another session, here or on the computer.
    func testTheyGoWithAPaneThatMoves() async throws {
        let panes = try await makePanes()
        let host = panes.host("block:g"), server = panes.rig.server
        let block: JSONObject = ["block_id": "block:g", "creator_name": Self.browser, "flavor": "\(Self.browser).browser",
                                 "host_id": "host-a", "label": "files", "ui": ["terminal"]]
        server.views["session:2"] = SessionView(ServerEventsTests.view("session:2", others: [block]))
        server.views["session:1"] = SessionView(ServerEventsTests.view("session:1"))
        // Its stream starts anew there and gets no further than this.
        panes.rig.fake.hold(["data.connect"])
        panes.pool.moved(server: server.id, blocks: ["block:g"], from: "session:1", to: "session:2")
        await settle()
        XCTAssertTrue(host.keyBar.actionsAvailable)
        host.stream.fence.reset()
        let rows = try XCTUnwrap(host.keyBar.actionsMenu?()).children.compactMap { $0 as? UIMenu }.flatMap(\.children)
        UIControl().sendAction(try XCTUnwrap(rows.compactMap { $0 as? UIAction }.first { $0.title == "Copy Path" }))
        await wait("the run") { panes.rig.fake.count("client.action") == 1 }
        XCTAssertEqual(panes.rig.fake.calls("client.action").last?.str("session_id"), "session:2")
        host.evict()
        panes.stop()
    }

    /// What is observed has come through.
    private func settle() async { try? await Task.sleep(for: .milliseconds(50)) }

    // MARK: Copy Path

    private func copied(_ rig: ServerEventsTests.Rig, _ block: String, _ creator: String, _ text: String) {
        rig.fake.send(session: "session:1", event: "block_event",
                      ["block_id": block, "creator_name": creator, "name": "clipboard_written",
                       "payload": ["text": text, "id": 1, "bytes": text.utf8.count] as JSONObject])
    }

    func testACopyGoesToItsOwnPaneAndAShellsIsNotTakenTwice() async throws {
        let rig = try await makeRig()
        var got: [String] = []
        let pane = TerminalStream(control: rig.server.control, sessionID: "session:1", blockID: "block:f")
        let shell = TerminalStream(control: rig.server.control, sessionID: "session:1", blockID: "block:1a")
        pane.onCopied = { got.append("pane " + $0) }
        shell.onCopied = { got.append("shell " + $0) }
        pane.start()
        shell.start()
        copied(rig, "block:1a", ServerEventsTests.terminal, "x")
        copied(rig, "block:gone", Self.browser, "y")
        copied(rig, "block:f", Self.browser, "/tmp/a b.txt")
        let came = await eventually { !got.isEmpty }
        XCTAssertTrue(came)
        XCTAssertEqual(got, ["pane /tmp/a b.txt"])
        pane.stop()
        shell.stop()
        rig.stop()
    }

    /// Copy Path from the menu and from the palette reaches the clipboard, also while either still
    /// closes over the pane; a copy nobody here asked for doesn't.
    func testOnlyTheCopyOfTheActionJustRunHereIsTaken() async throws {
        let panes = try await makePanes()
        let host = panes.host("block:f"), front = panes.rig.model.front
        host.stream.onCopied?("typed")
        XCTAssertEqual(panes.copied, [], "nobody ran anything")

        try panes.pick("Copy Path", in: "block:f")
        let ran = await eventually { panes.rig.fake.count("client.action") == 1 }
        XCTAssertTrue(ran)
        host.coverChanged(covered: true)
        panes.host("block:g").stream.onCopied?("other pane")
        host.stream.onCopied?("/tmp/menu")
        host.stream.onCopied?("again")
        host.coverChanged(covered: false)
        XCTAssertEqual(panes.copied, ["block:f /tmp/menu"])

        front.palette.open(.commands, target: GoToTarget(serverID: panes.rig.server.id, sessionID: "session:1", windowID: "window:1", blockID: "block:f"))
        let under = await eventually { host.underPalette }
        XCTAssertTrue(under)
        let goTo = try XCTUnwrap(front.goTo)
        goTo.run(try XCTUnwrap(goTo.rows.first { $0.title == "Copy Path" }).id)
        let again = await eventually { panes.rig.fake.count("client.action") == 2 }
        XCTAssertTrue(again)
        host.stream.onCopied?("/tmp/palette")
        XCTAssertEqual(panes.copied, ["block:f /tmp/menu", "block:f /tmp/palette"])
        panes.stop()
    }

    /// Away for a moment, or something over the pane as it comes: dropped, and not kept.
    func testACopyThatFindsThePersonGoneIsDropped() async throws {
        let panes = try await makePanes()
        let host = panes.host("block:f"), front = panes.rig.model.front
        let cases: [(String, @MainActor () async -> Void, @MainActor () async -> Void)] = [
            ("the app left and is back", { host.appActiveChanged(false); host.appActiveChanged(true) }, {}),
            ("another pane was active", { host.isActive = false; host.isActive = true }, {}),
            ("locked", { host.setLocked(true) }, { host.setLocked(false) }),
            ("the palette is up", {
                front.palette.open(.anything, target: nil)
                _ = await eventually { host.underPalette }
            }, { front.palette.close(); _ = await eventually { !host.underPalette } }),
        ]
        for (n, (name, away, back)) in cases.enumerated() {
            try panes.pick("Copy Path", in: "block:f")
            let ran = await eventually { panes.rig.fake.count("client.action") == n + 1 }
            XCTAssertTrue(ran, name)
            await away()
            host.stream.onCopied?("/tmp/\(n)")
            await back()
            host.stream.onCopied?("/tmp/\(n) later")
            try? await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(panes.copied, [], name)
        }
        panes.stop()
    }

    func testARunHasOneCopyFromItsLeavingToShortlyAfterItsAnswer() {
        let t0 = Date()
        func takes(_ at: TimeInterval, _ change: (inout RunCopy) -> Void) -> Bool {
            var c = RunCopy()
            change(&c)
            return c.take(at: t0.addingTimeInterval(at))
        }
        XCTAssertFalse(takes(0) { _ in })
        XCTAssertTrue(takes(9) { $0.left(at: t0) })
        XCTAssertFalse(takes(11) { $0.left(at: t0) })
        XCTAssertTrue(takes(12.5) { $0.left(at: t0); $0.ended(ran: true, at: t0.addingTimeInterval(12)) }, "a slow link")
        XCTAssertFalse(takes(3) { $0.left(at: t0); $0.ended(ran: true, at: t0.addingTimeInterval(1)) })
        XCTAssertFalse(takes(1) { $0.left(at: t0); $0.ended(ran: false, at: t0) })
        XCTAssertFalse(takes(1) { $0.ended(ran: true, at: t0) }, "it never left")
        XCTAssertFalse(takes(1) { $0.left(at: t0); $0.drop(); $0.ended(ran: true, at: t0) })
        XCTAssertFalse(takes(1) { $0.left(at: t0); _ = $0.take(at: t0) }, "one copy for a run")
    }

    func testTheKeyTakesTheAttachKeysPlaceAndTypesNothing() {
        let bar = KeyBar()
        XCTAssertFalse(bar.leftCaps.map(\.key).contains("actions"))
        bar.actionsAvailable = true
        XCTAssertEqual(bar.leftCaps.map(\.key), ["palette", "compose", "actions"])
        XCTAssertEqual(bar.leftCaps.last?.menuButton?.accessibilityLabel, "Actions")
        XCTAssertNil(KeyBar.bytes(for: "actions", appCursor: false))
        bar.actionsAvailable = false
        XCTAssertEqual(bar.leftCaps.map(\.key), ["palette", "compose"])
    }

    func testThePaletteListsThemForThatPaneOnly() async throws {
        let rig = try await makeRig()
        func rows(_ block: String) -> [GoToItem] {
            var c = GoToSource.Copy()
            let t = GoToTarget(serverID: rig.server.id, sessionID: "session:1", windowID: "window:1", blockID: block)
            GoToCommands.add([rig.server], target: t, waitingCount: 0, into: &c)
            return c.items.filter { ["Copy Path", "Open Parent", "Rename"].contains($0.title) }
        }
        XCTAssertEqual(rows("block:f").map(\.title), ["Open Parent", "Copy Path"])
        XCTAssertEqual(rows("block:f").last?.category, "File")
        XCTAssertEqual(rows("block:1a").count, 0)
        rig.stop()
    }
}
