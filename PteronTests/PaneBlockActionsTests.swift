import RexKit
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

    private func rig(server: Int = 69, down: Bool = false) async throws -> ServerEventsTests.Rig {
        let rig = try await ServerEventsTests.Rig(revision: 69, serverRevision: server, creators: .result(Self.creators(down: down)))
        rig.setOther(["block_id": "block:f", "creator_name": Self.browser, "flavor": "\(Self.browser).browser",
                      "host_id": "host-a", "label": "files", "ui": "terminal"])
        await rig.connect()
        return rig
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }

    private func titles(_ rig: ServerEventsTests.Rig, _ block: String) -> [String] {
        rig.server.blockActions(rig.server.blockInfo(session: "session:1", block: block)).map(\.title)
    }

    func testOnlyAPaneThatIsNoShellHasThem() async throws {
        let rig = try await rig()
        XCTAssertEqual(titles(rig, "block:f"), ["Open Parent", "Copy Path"])
        XCTAssertEqual(titles(rig, "block:1a"), [], "a shell keeps its own rows")
        XCTAssertEqual(titles(rig, "block:none"), [])
        rig.stop()
        let asks = try await self.rig(server: 75)
        XCTAssertEqual(titles(asks, "block:f"), ["Open Parent", "Copy Path", "Rename"])
        asks.stop()
        let down = try await self.rig(down: true)
        XCTAssertEqual(titles(down, "block:f"), [])
        down.stop()
    }

    func testTheMenuIsByCategoryAndRunsWhatWasPicked() async throws {
        let rig = try await rig()
        var ran: [String] = []
        let a = PaneBlockActions(server: rig.server, sessionID: "session:1", blockID: "block:f") { ran.append($0.name) }
        let sections = a.menu().children.compactMap { $0 as? UIMenu }
        XCTAssertEqual(sections.map(\.title), ["Browse", "File"])
        XCTAssertEqual(sections.last?.children.map(\.title), ["Copy Path"])
        XCTAssertEqual((sections.last?.children.first as? UIAction)?.subtitle, "About Copy Path.")
        XCTAssertNil(a.lastRun)
        a.run(try XCTUnwrap(a.actions.last))
        XCTAssertEqual(ran, ["\(Self.browser).copy_path"])
        XCTAssertNotNil(a.lastRun)
        rig.stop()
    }

    func testALongListIsCutAndOneCategoryHasNoHeader() throws {
        let methods = Dictionary(uniqueKeysWithValues: (0..<200).map { ("m\($0)", Self.titled("Action \($0)", "Same") as Any) })
        let c = CreatorCatalog(["creators": [["name": "com.example.note", "api": ["methods": methods] as JSONObject] as JSONObject]])
        let s = PaneBlockActions.sections(c.actions(creator: "com.example.note", host: nil, asks: true))
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s.first?.actions.count, PaneBlockActions.most)
    }

    /// The pane's id goes with the run and no `args`: nothing acts on the Mac's selection.
    func testARunNamesItsPane() async throws {
        let rig = try await rig()
        let stream = TerminalStream(control: rig.server.control, sessionID: "session:1", blockID: "block:f")
        stream.perform(action: "\(Self.browser).copy_path", args: nil, origin: .palette, title: "Copy Path") { _ in }
        let ran = await eventually { rig.fake.count("client.action") == 1 }
        XCTAssertTrue(ran)
        let call = rig.fake.calls("client.action").first
        XCTAssertEqual(call?.str("block_id"), "block:f")
        XCTAssertNil(call?["args"])
        stream.stop()
        rig.stop()
    }

    // MARK: Copy Path

    private func copied(_ rig: ServerEventsTests.Rig, _ block: String, _ creator: String, _ text: String) {
        rig.fake.send(session: "session:1", event: "block_event",
                      ["block_id": block, "creator_name": creator, "name": "clipboard_written",
                       "payload": ["text": text, "id": 1, "bytes": text.utf8.count] as JSONObject])
    }

    func testACopyGoesToItsOwnPaneAndAShellsIsNotTakenTwice() async throws {
        let rig = try await rig()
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

    /// The rule for a shell's copy: only the pane the person works in may write.
    func testACopyMeetsTheClipboardsGate() async throws {
        let rig = try await rig()
        let stream = TerminalStream(control: rig.server.control, sessionID: "session:1", blockID: "block:f")
        let host = TerminalHost(stream: stream, sizing: .mirror, fontSize: 12, theme: ThemeStore.fallback)
        host.blockActions = PaneBlockActions(server: rig.server, sessionID: "session:1", blockID: "block:f") { _ in }
        XCTAssertTrue(host.keyBar.actionsAvailable)
        var texts: [String] = []
        host.term.core.clipboard.setSink { texts.append($0) }
        stream.onCopied?("behind")
        let refused = await eventually { host.term.core.clipboard.dropped == 1 }
        XCTAssertTrue(refused, "a host that isn't on screen")
        host.term.core.clipboard.setGate { true }
        stream.onCopied?("/tmp/a")
        let wrote = await eventually { texts == ["/tmp/a"] }
        XCTAssertTrue(wrote)
        rig.stop()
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
        let rig = try await rig()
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
