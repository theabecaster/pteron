import Foundation
import GlanceModel
import RexKit
import Testing
@testable import Pteron

/// What was shared from another app, on its way into a draft (docs/architecture.md, Share to
/// Pteron). Its box is a temporary folder: no test touches an App Group.
@MainActor
@Suite final class ShareIntakeTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
    private let key = TerminalHostPool.Key(server: UUID(), session: "s", block: "b")
    private var said: [(text: String, action: Notice.Action?)] = []
    private var box: ShareBox { ShareBox(directory: root) }

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }

    private func row(_ block: String = "b") -> ShareTargets.Row {
        .init(server: key.server.uuidString, serverName: "desk", session: "s", window: "w", block: block, kind: "claude", symbol: "asterisk",
              name: "Claude", place: "s › w", seen: Date())
    }

    @discardableResult
    private func share(_ text: String = "", files: [String] = [], to row: ShareTargets.Row? = nil, at date: Date = Date()) throws -> SharedItem {
        let id = UUID(), folder = try box.begin(id, now: date)
        var item = SharedItem(id: id, made: date, target: row ?? self.row(), text: text.isEmpty ? nil : text)
        for (i, name) in files.enumerated() {
            item.files.append(try box.write(Data("file \(i)".utf8), as: name, index: i, into: folder, before: item.bytes))
        }
        try box.commit(item, in: folder)
        return item
    }

    /// A launch of the app over the same disk.
    private func launch(place: @escaping (ShareTargets.Row) -> ShareIntake.Place) -> (ShareIntake, ComposeIntake) {
        let compose = ComposeIntake(store: DraftStore(folder: root.appendingPathComponent("Drafts")), say: { _ in })
        compose.load()
        let root = root
        let intake = ShareIntake(files: ShareFiles { ShareBox(directory: root) }, compose: compose) { [weak self] in self?.said.append(($0, $1)) }
        intake.place = place
        return (intake, compose)
    }

    private func done(_ intake: ShareIntake) async { while let work = intake.work { await work.value } }

    @Test func aSharedFileWaitsInItsAgentsDraftAndNothingIsLeftBehind() async throws {
        try share("Look at this", files: ["shot.png", "shot.png"])
        let (intake, compose) = launch { [key] _ in .here(key) }
        intake.look()
        await done(intake)
        let slot = compose.slots.slot(for: key)
        #expect(slot.text == "Look at this")
        #expect(slot.draft.files.map(\.name) == ["shot.png", "shot.png"])
        #expect(slot.draft.files.map { try? String(contentsOf: slot.url(of: $0), encoding: .utf8) } == ["file 0", "file 1"])
        #expect(slot.open, "Compose is open when the person gets there")
        #expect(compose.slots.count == 1)
        #expect(box.items().isEmpty && intake.waiting.isEmpty)
        #expect(said.map(\.text) == ["2 files are in Claude's draft."] && said.first?.action?.title == "Show Pane")
    }

    /// The app ends at each point between taking an item and letting go of it: the next launch
    /// has it once.
    @Test func anItemIsInTheDraftOnceWheneverTheAppEnds() async throws {
        let item = try share("once", files: ["a.txt"])
        // Added, but the drafts never reached the disk.
        let (first, unsaved) = launch { [key] _ in .here(key) }
        _ = first
        #expect(await unsaved.ready())
        unsaved.add(DraftItem(id: item.id, pieces: [.text("once")]), to: key, show: .quietly)
        #expect(box.items().count == 1)
        // On disk, but the item was still in the box.
        let (_, saved) = launch { _ in .unknown }
        #expect(await saved.ready())
        saved.add(DraftItem(id: item.id, pieces: [.text("once")]), to: key, show: .quietly)
        await saved.flush()
        #expect(box.items().count == 1)
        for _ in 0..<2 {
            let (next, compose) = launch { [key] _ in .here(key) }
            next.look()
            await done(next)
            #expect(compose.slots.slot(for: key).text == "once")
            #expect(box.items().isEmpty)
        }
        #expect(said.isEmpty, "nothing new to tell")
    }

    /// Drafts that can't be written keep the item where it is.
    @Test func aFullDiskKeepsTheItem() async throws {
        try share("kept")
        let folder = root.appendingPathComponent("Drafts")
        let (intake, compose) = launch { [key] _ in .here(key) }
        #expect(await compose.ready())
        // A folder in the file's place: the write fails.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("drafts.json/x"), withIntermediateDirectories: true)
        intake.look()
        await done(intake)
        #expect(compose.slots.slot(for: key).text == "kept")
        #expect(box.items().count == 1)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("drafts.json"))
        intake.look()
        await done(intake)
        #expect(compose.slots.slot(for: key).text == "kept" && box.items().isEmpty)
    }

    @Test func nothingIsDecidedWhileTheComputerIsAway() async throws {
        try share("later")
        var known = false
        let (intake, compose) = launch { [key] _ in known ? .here(key) : .unknown }
        intake.look()
        await done(intake)
        #expect(compose.slots.count == 0 && said.isEmpty && box.items().count == 1)
        known = true
        intake.check()
        await done(intake)
        #expect(compose.slots.slot(for: key).text == "later" && box.items().isEmpty)
    }

    @Test func aClosedPanesItemWaitsUntilAnotherAgentIsPicked() async throws {
        let item = try share(files: ["shot.png"])
        let other = TerminalHostPool.Key(server: key.server, session: "s", block: "c")
        let (intake, compose) = launch { $0.block == "c" ? .here(other) : .gone(.paneClosed) }
        var asked: [SharedItem] = []
        intake.ask = { asked.append($0) }
        intake.look()
        await done(intake)
        #expect(said.map(\.text) == ["The pane for shot.png closed."])
        #expect(compose.slots.count == 0 && box.items() == [item])
        intake.check()
        await done(intake)
        #expect(said.count == 1, "told once a visit")
        said.first?.action?.run()
        #expect(asked == [item])
        intake.send(item.id, to: row("c"))
        await done(intake)
        #expect(compose.slots.slot(for: other).draft.files.count == 1 && box.items().isEmpty)
    }

    @Test func aRemovedComputersItemGoesAndSoDoesAnOldOne() async throws {
        try share("a", to: row())
        try share("b", at: Date(timeIntervalSinceNow: -8 * 86400))
        let (intake, compose) = launch { _ in .removed }
        intake.look()
        await done(intake)
        #expect(box.items().isEmpty && compose.slots.count == 0)
        #expect(said.count == 1 && said[0].text.hasPrefix(Messages.sharedExpired) && said[0].text.contains("a computer you removed"))
    }

    /// More files than a draft holds: all of them wait, and no copy is left.
    @Test func whatDoesNotFitGoesOnWaiting() async throws {
        defer { Notice.shared.dismiss() }
        try share(files: (0..<6).map { "\($0).txt" })
        try share(files: (6..<12).map { "\($0).txt" })
        let (intake, compose) = launch { [key] _ in .here(key) }
        intake.look()
        await done(intake)
        let slot = compose.slots.slot(for: key)
        #expect(slot.draft.files.count == 6 && box.items().count == 1)
        slot.draft = ComposeDraft()
        intake.look(returned: true)
        await done(intake)
        #expect(slot.draft.files.count == 6 && box.items().isEmpty)
    }

    @Test func anAppWithoutTheAppGroupDoesNothing() async {
        let compose = ComposeIntake()
        let intake = ShareIntake(files: ShareFiles { nil }, compose: compose) { [weak self] in self?.said.append(($0, $1)) }
        intake.machines = { [.init(id: "a", name: "a", rows: [])] }
        intake.look()
        await done(intake)
        await intake.write().value
        #expect(said.isEmpty && intake.waiting.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("share").path))
    }

    // MARK: Where an agent is

    private func model() throws -> (AppModel, ServerConnection) {
        let defaults = try #require(UserDefaults(suiteName: "share-\(UUID().uuidString)"))
        let model = AppModel(prefs: Prefs(defaults: defaults), connect: false)
        let server = ServerConnection(config: ServerConfig(name: "desk", url: "https://desk-rex.tail1234.ts.net"),
                                      prefs: model.prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers = [server]
        server.sessions = [SessionEntry(id: "s1", label: "api")]
        let blocks = ["near", "shell"].map { ["block_id": $0, "creator_name": "com.superlogical.terminal"] as JSONObject }
        let tab: JSONObject = ["window_id": "w1", "layers": [["kind": "tiled", "blocks": blocks] as JSONObject]]
        server.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "active_window_id": "w1", "windows": [tab]])]
        var meta = BlockMeta()
        meta.statuses = ["claude": ProgramStatus(["id": "claude", "app": "claude", "state": "idle"])]
        server.meta["near"] = meta
        server.phase = .online
        server.synced = true
        server.agentsWereRead()
        return (model, server)
    }

    @Test func onlyThatAgentInThatPaneGetsAnItem() throws {
        let (model, server) = try model()
        let row = try #require(Self.rows(server).first)
        #expect(Self.rows(server).map(\.block) == ["near"] && row.name == "Claude" && row.place.hasPrefix("api"))
        #expect(model.sharePlace(row) == .here(.init(server: server.id, session: "s1", block: "near")))
        // Its tab moved to another session.
        var moved = row
        moved.session = "gone"
        #expect(model.sharePlace(moved) == .here(.init(server: server.id, session: "s1", block: "near")))
        // Another agent, or a shell, is there now.
        var codex = row
        codex.kind = "codex"
        #expect(model.sharePlace(codex) == .gone(.agentEnded))
        server.meta["near"] = BlockMeta()
        #expect(model.sharePlace(row) == .gone(.agentEnded))
        var closed = row
        closed.block = "closed"
        #expect(model.sharePlace(closed) == .gone(.paneClosed))
        // Not known now: nothing is decided.
        server.agentsWentStale()
        #expect(model.sharePlace(closed) == .unknown)
        server.phase = .idle
        #expect(model.sharePlace(row) == .unknown)
        #expect(AppModel.shareMachine(server).rows == nil)
        model.servers = []
        #expect(model.sharePlace(row) == .removed)
    }

    private static func rows(_ server: ServerConnection) -> [ShareTargets.Row] { AppModel.shareMachine(server).rows ?? [] }

    @Test func theSampleComputerIsNotListed() throws {
        let (model, server) = try model()
        let sample = ServerConnection(config: SampleComputer.config, prefs: model.prefs, notifier: model.notifier, deviceID: "a1b2c3d4")
        model.servers = [server, sample]
        #expect(model.share.machines().map(\.id) == [server.id.uuidString])
    }

    @Test func theListIsWrittenAsItWasAtTheCall() async throws {
        let (intake, _) = launch { _ in .unknown }
        var rows: [ShareTargets.Row]? = [row()]
        intake.machines = { [key] in [.init(id: key.server.uuidString, name: "desk", rows: rows)] }
        let written = intake.write()
        rows = nil
        await written.value
        #expect(box.targets()?.rows.map(\.block) == ["b"])
        await intake.write().value
        #expect(box.targets()?.rows.map(\.block) == ["b"], "a computer that is away keeps its rows")
    }
}
