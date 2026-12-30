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
            let source = root.appendingPathComponent("source")
            try Data("file \(i)".utf8).write(to: source)
            item.files.append(try box.copy(source, as: name, index: i, into: folder, before: item.bytes))
        }
        try box.commit(item, in: folder)
        return item
    }

    /// A launch of the app over a disk: the same one, or what `death` left.
    private func launch(on disk: URL? = nil, place: @escaping (ShareTargets.Row) -> ShareIntake.Place) -> (ShareIntake, ComposeIntake) {
        let root = disk ?? root
        let compose = ComposeIntake(store: DraftStore(folder: root.appendingPathComponent("Drafts")), say: { _ in })
        compose.load()
        let intake = ShareIntake(files: ShareFiles { ShareBox(directory: root) }, compose: compose) { [weak self] in self?.said.append(($0, $1)) }
        intake.place = { row, _ in place(row) }
        return (intake, compose)
    }

    /// The disk as it is if the app ends at this moment: a copy, so what the app goes on to write
    /// doesn't reach it.
    private func death() throws -> URL {
        let disk = root.appendingPathComponent("death-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: disk.appendingPathComponent("share"), withIntermediateDirectories: true)
        // Not `share/tmp`: what was taken out is deleted from there meanwhile.
        for name in ["share/inbox", "Drafts"] where FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) {
            try FileManager.default.copyItem(at: root.appendingPathComponent(name), to: disk.appendingPathComponent(name))
        }
        return disk
    }

    /// What two launches after that death show, one after the other: every draft of the pane, with
    /// what is in its files.
    private func drafts(after disk: URL) async -> [[String]] {
        var shown: [[String]] = []
        for _ in 0..<2 {
            let (next, compose) = launch(on: disk) { [key] _ in .here(key) }
            next.look()
            await done(next)
            await compose.flush()
            let slot = compose.slots.slot(for: key)
            shown.append(([slot.draft] + slot.unsent).filter { !$0.isEmpty }.map { draft in
                ([draft.text] + draft.files.map { (try? String(contentsOf: slot.url(of: $0), encoding: .utf8)) ?? "no file" }).joined(separator: "|")
            })
            #expect(ShareBox(directory: disk).ids() == [], "nothing is left in the App Group")
        }
        return shown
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

    /// The app ends at each point between finding an item and letting go of it: the next launch
    /// has it once, whole.
    @Test func anItemIsThereOnceWheneverTheAppEnds() async throws {
        try share("once", files: ["a.txt"])
        var deaths: [URL] = [try death()]
        let (intake, compose) = launch { [key] _ in .here(key) }
        // Asked before the copies, before the write, and between the write and the draft.
        intake.place = { [key] _, _ in
            if let disk = try? self.death() { deaths.append(disk) }
            return .here(key)
        }
        #expect(await compose.ready())
        let slot = compose.slots.slot(for: key)
        // As it joins the draft, and the item has left the App Group.
        slot.shown = { if let disk = try? self.death() { deaths.append(disk) } }
        intake.look()
        await done(intake)
        slot.shown = nil
        deaths.append(try death())
        await compose.flush()
        deaths.append(try death())
        #expect(deaths.count >= 7)
        for (i, disk) in deaths.enumerated() { #expect(await drafts(after: disk) == [["once|file 0"], ["once|file 0"]], "death \(i)") }
    }

    /// Sent the moment it is in the draft, and the app ends once that is on disk: it is there once,
    /// and says that it may be in the pane.
    @Test(arguments: [false, true]) func whatWasSentIsThereOnce(fileAlone: Bool) async throws {
        let item = try share("once", files: ["a.txt"])
        let (intake, compose) = launch { [key] _ in .here(key) }
        #expect(await compose.ready())
        let slot = compose.slots.slot(for: key)
        var sent: ComposeDraft?
        slot.shown = {
            guard sent == nil, slot.draft.joined == [item.id], let file = slot.draft.files.first else { return }
            slot.shown = nil
            sent = fileAlone ? slot.startSend(file: file.id) : slot.startSend()
            #expect(self.box.ids() == [], "it left the App Group before it could be sent")
        }
        intake.look()
        await done(intake)
        #expect(sent != nil)
        #expect(await slot.secure())
        let disk = try death()
        #expect(await drafts(after: disk) == Array(repeating: fileAlone ? ["once", "|file 0"] : ["once|file 0"], count: 2))
        let (_, next) = launch(on: disk) { [key] _ in .here(key) }
        #expect(await next.ready())
        let back = next.slots.slot(for: key)
        #expect((fileAlone ? back.unsent.first : back.draft)?.maybeTyped == true)
    }

    /// What was typed there stays a draft of its own if the app ends before the two are one.
    @Test func aDraftThatIsThereIsNeitherChangedNorLost() async throws {
        try share("once")
        let (intake, compose) = launch { [key] _ in .here(key) }
        #expect(await compose.ready())
        let slot = compose.slots.slot(for: key)
        slot.text = "typed"
        var asked = 0, disk: URL?
        intake.place = { [key] _, _ in
            asked += 1
            if asked == 3 { disk = try? self.death() }
            return .here(key)
        }
        intake.look()
        await done(intake)
        #expect(slot.text == "typed\n\nonce")
        #expect(await drafts(after: try #require(disk)) == [["typed", "once"], ["typed", "once"]])
    }

    /// More than the drafts remember of other things they took.
    @Test func manyThatWaitAreEachAddedOnce() async throws {
        let count = ComposeIntake.takenLimit + 6
        for i in 0..<count { try share("item \(i).") }
        let (intake, compose) = launch { [key] _ in .here(key) }
        var disk: URL?, asked = 0
        intake.place = { [key] _, _ in
            asked += 1
            // As the last one is on disk and still in the App Group.
            if asked == count * 3 { disk = try? self.death() }
            return .here(key)
        }
        intake.look()
        await done(intake)
        let text = compose.slots.slot(for: key).text
        for i in 0..<count { #expect(text.components(separatedBy: "item \(i).").count == 2) }
        let after = await drafts(after: try #require(disk)).map { $0.joined(separator: "\n") }
        for i in 0..<count { #expect(after.allSatisfy { $0.components(separatedBy: "item \(i).").count == 2 }) }
        #expect(compose.received.isEmpty && box.ids() == [])
    }

    /// Drafts that can't be written: the item stays where it is, and the draft never shows it.
    @Test func aFullDiskKeepsTheItem() async throws {
        try share("kept", files: ["a.txt"])
        let folder = root.appendingPathComponent("Drafts")
        let (intake, compose) = launch { [key] _ in .here(key) }
        #expect(await compose.ready())
        // A folder in the file's place: the write fails.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("drafts.json/x"), withIntermediateDirectories: true)
        intake.look()
        await done(intake)
        #expect(compose.slots.slot(for: key).draft.isEmpty)
        #expect(box.items().count == 1 && compose.received.isEmpty)
        #expect(said.count == 1 && said[0].text.contains("Couldn't add a.txt"))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("drafts.json"))
        intake.look(returned: true)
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
        #expect(await intake.pick(row("c"), for: item.id))
        await done(intake)
        #expect(compose.slots.slot(for: other).draft.files.count == 1 && box.items().isEmpty)
    }

    /// The app ends right after the choice, and the first agent is back: the choice holds.
    @Test func aPickedAgentIsRememberedByTheNextLaunch() async throws {
        let item = try share("hers")
        let (intake, _) = launch { $0.block == "c" ? .unknown : .gone(.agentEnded) }
        intake.look()
        await done(intake)
        #expect(await intake.pick(row("c"), for: item.id))
        let disk = try death(), other = TerminalHostPool.Key(server: key.server, session: "s", block: "c")
        let (next, compose) = launch(on: disk) { [key] in .here($0.block == "c" ? other : key) }
        next.look()
        await done(next)
        #expect(compose.slots.slot(for: other).text == "hers" && compose.slots.slot(for: key).draft.isEmpty)
    }

    /// The pane goes, or the person deletes the item, at each wait on its way: nothing is added.
    @Test func whatChangesWhileItIsAddedStopsIt() async throws {
        for step in 2...3 {
            for deleted in [true, false] {
                let item = try share("no", files: ["a.txt"])
                let (intake, compose) = launch { _ in .unknown }
                var asked = 0
                intake.place = { [key] _, _ in
                    asked += 1
                    if asked == step - 1, deleted { Task { #expect(await intake.delete(item.id)) } }
                    return asked < step || deleted ? .here(key) : .unknown
                }
                intake.look()
                await done(intake)
                #expect(compose.slots.slot(for: key).draft.isEmpty && compose.received.isEmpty)
                if deleted {
                    await eventually { box.items().isEmpty }
                    #expect(box.items().isEmpty)
                } else {
                    #expect(box.items() == [item])
                    box.remove(item.id)
                }
                await compose.flush()
            }
        }
    }

    /// The person picks another agent, or deletes the item, while it is written to the first one's
    /// draft: once the list has gone that holds, also for a launch after it.
    @Test(arguments: [true, false]) func theLastWishWinsWhileAnItemIsAdded(deleted: Bool) async throws {
        let item = try share("hers", files: ["a.txt"]), other = TerminalHostPool.Key(server: key.server, session: "s", block: "c")
        let (intake, compose) = launch { _ in .unknown }, choice = row("c")
        var asked = 0, wish: Task<Bool, Never>?
        intake.place = { [key] row, _ in
            asked += 1
            if asked == 2 { wish = Task { deleted ? await intake.delete(item.id) : await intake.pick(choice, for: item.id) } }
            // The other agent isn't known: only the choice can be on disk.
            return row.block == "c" ? .unknown : .here(key)
        }
        intake.look()
        await done(intake)
        #expect(await wish?.value == true)
        let disk = try death()
        #expect(compose.slots.slot(for: key).draft.isEmpty && compose.received.isEmpty)
        #expect(box.items().map(\.target?.block) == (deleted ? [] : ["c"]))
        let (next, after) = launch(on: disk) { [key] in .here($0.block == "c" ? other : key) }
        next.look()
        await done(next)
        #expect(after.slots.slot(for: key).draft.isEmpty)
        #expect(after.slots.slot(for: other).text == (deleted ? "" : "hers"))
    }

    /// The agent ends while the item is written to its draft: the drafts on disk hold nothing of it.
    @Test func anItemThatIsTakenBackIsGoneFromDiskAtOnce() async throws {
        try share("no", files: ["a.txt"])
        let (intake, _) = launch { _ in .unknown }
        var asked = 0
        intake.place = { [key] _, _ in
            asked += 1
            return asked < 3 ? .here(key) : .gone(.agentEnded)
        }
        intake.look()
        await done(intake)
        let read = try #require(await DraftStore(folder: try death().appendingPathComponent("Drafts")).load())
        #expect(asked >= 3 && read.drafts.entries.isEmpty && read.drafts.shared == nil)
        #expect(box.items().count == 1)
    }

    /// A disk that is full only for a while: the item goes in by itself, and no copy stays meanwhile.
    @Test func anItemIsTriedAgainOnceDraftsCanBeWritten() async throws {
        try share("kept", files: ["a.txt"])
        let folder = root.appendingPathComponent("Drafts"), files = folder.appendingPathComponent("files")
        let (intake, compose) = launch { [key] _ in .here(key) }
        #expect(await compose.ready())
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("drafts.json/x"), withIntermediateDirectories: true)
        intake.look()
        await done(intake)
        await compose.flush()
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.path).isEmpty)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("drafts.json"))
        await compose.flush()
        await done(intake)
        #expect(compose.slots.slot(for: key).text == "kept" && box.items().isEmpty)
    }

    @Test func aRemovedComputersItemGoesAndSoDoesAnOldOne() async throws {
        try share("a", to: row())
        try share("b", at: Date(timeIntervalSinceNow: -8 * 86400))
        let (intake, compose) = launch { _ in .removed }
        intake.look()
        await done(intake)
        #expect(box.items().isEmpty && compose.slots.count == 0)
        #expect(said.count == 1 && said[0].text.hasPrefix(Messages.sharedExpired) && said[0].text.contains("a computer you removed"))
        #expect(!box.hasExpired)
    }

    /// More files than a draft holds: all of them wait, one notice says both, and they go in once
    /// the draft has room.
    @Test func whatDoesNotFitGoesOnWaiting() async throws {
        try share(files: (0..<6).map { "\($0).txt" })
        try share(files: (6..<12).map { "\($0).txt" }, at: Date(timeIntervalSinceNow: 1))
        let (intake, compose) = launch { [key] _ in .here(key) }
        intake.look()
        await done(intake)
        let slot = compose.slots.slot(for: key)
        #expect(slot.draft.files.count == 6 && box.items().count == 1)
        #expect(said.count == 1 && said[0].text.contains("6 files wait: A draft holds up to 10 files.") && said[0].text.contains("are in Claude's draft"))
        #expect(said.first?.action?.title == "Show Pane")
        intake.look()
        await done(intake)
        #expect(said.count == 1, "told once a visit")
        slot.draft = ComposeDraft()
        await compose.flush()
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
        server.views = ["s1": SessionView(["revision": 1, "session_id": "s1", "label": "api", "active_window_id": "w1", "windows": [tab]])]
        server.meta["near"] = Self.claude()
        server.knownMeta["near"] = [.foreground, .statuses]
        server.phase = .online
        server.synced = true
        server.agentsWereRead()
        return (model, server)
    }

    private static func claude(pid: Int? = 7, program: String? = "claude", title: String? = nil) -> BlockMeta {
        var meta = BlockMeta()
        meta.statuses = ["claude": ProgramStatus(["id": "claude", "app": "claude", "state": "idle"])]
        meta.foregroundPID = pid
        meta.foreground = program
        meta.title = title
        return meta
    }

    /// The next run of the same agent, a shell with the title or the status an agent left, and an
    /// agent that can't be told from another: none gets the item by itself.
    @Test func anotherRunOfTheAgentGetsNothing() throws {
        let (model, server) = try model()
        let row = try #require(Self.rows(server).first)
        #expect(row.pid == 7 && row.program == "claude")
        server.meta["near"] = Self.claude(pid: 8)
        #expect(model.sharePlace(row) == .gone(.agentEnded) && model.sharePlace(row, picked: true) == .gone(.agentEnded))
        server.meta["near"] = Self.claude(program: "zsh", title: "✳ Claude Code")
        #expect(model.sharePlace(row) == .gone(.agentEnded) && Self.rows(server).isEmpty)
        // A process that couldn't be read, and a server that names none.
        server.meta["near"] = Self.claude()
        server.knownMeta["near"] = nil
        #expect(model.sharePlace(row) == .gone(.unsure))
        #expect(model.sharePlace(row, picked: true) == .gone(.unsure), "also when it was just picked")
        // It is being read again after an event that was dropped: nothing is said of the agent.
        server.droppedBlocks["near"] = "s1"
        #expect(model.sharePlace(row) == .unknown && model.sharePlace(row, picked: true) == .unknown)
        server.droppedBlocks = [:]
        server.metaReads[1] = ["near": MetaHeard()]
        #expect(model.sharePlace(row, picked: true) == .unknown)
        server.metaReads = [:]
        server.knownMeta["near"] = [.foreground, .statuses]
        server.meta["near"] = Self.claude(pid: nil)
        let old = try #require(Self.rows(server).first)
        #expect(model.sharePlace(old) == .gone(.unsure))
        #expect(model.sharePlace(old, picked: true) == .here(.init(server: server.id, session: "s1", block: "near")))
    }

    /// The pane closes, or its tab moves, while the item's file is copied: its session's layout
    /// isn't known then, though the view still holds the pane.
    @Test func aPaneWhoseLayoutIsNotKnownGetsNothing() async throws {
        let (model, server) = try model()
        let row = try #require(Self.rows(server).first), item = try share("no", files: ["a.txt"], to: row)
        let (intake, compose) = launch { _ in .unknown }
        var asked = 0
        intake.place = { row, picked in
            asked += 1
            if asked == 2 { server.refreshView("s1") }
            return model.sharePlace(row, picked: picked)
        }
        #expect(model.sharePlace(row) != .unknown)
        intake.look()
        await done(intake)
        #expect(asked >= 2 && model.sharePlace(row) == .unknown)
        #expect(compose.slots.count == 0 || compose.slots.slot(for: .init(server: server.id, session: "s1", block: "near")).draft.isEmpty)
        #expect(box.items() == [item])
        // A tab this phone is moving.
        let (other, moving) = try self.model()
        let there = try #require(Self.rows(moving).first)
        moving.transferring = ["near"]
        #expect(other.sharePlace(there) == .unknown)
    }

    @Test func twoAgentsOfOneTabHaveDifferentRows() throws {
        let (_, server) = try model()
        server.meta["near"] = Self.claude(title: "✳ Fix tests")
        server.meta["shell"] = Self.claude(pid: 9, title: "✶ Write docs")
        let titled = Self.rows(server).map(\.place)
        #expect(titled.count == 2 && titled[0].hasSuffix("› Fix tests") && titled[1].hasSuffix("› Write docs"))
        server.meta["shell"] = Self.claude(pid: 9, title: "✳ Fix tests")
        let alike = Self.rows(server).map(\.place)
        #expect(alike[0].hasSuffix("› Pane 1") && alike[1].hasSuffix("› Pane 2"))
        #expect(WindowTitle.still("✶ Fix tests") == WindowTitle.still("⠋ Fix tests") && WindowTitle.still("~ x") == "~ x")
    }

    /// The decision a launch makes, by its arguments: a test launch, the sample computer's too,
    /// takes nothing that was shared.
    @Test(arguments: [[:], ["sample": "web-app/filters"], ["servers": "x"], ["autoOpen": "zz-none"]] as [[String: String]])
    func onlyTheAppsOwnLaunchesTakeWhatIsShared(_ arguments: [String: String]) throws {
        let launch = try #require(UserDefaults(suiteName: "launch-\(UUID().uuidString)"))
        for (name, value) in arguments { launch.set(value, forKey: name) }
        let prefs = Prefs(defaults: try #require(UserDefaults(suiteName: "share-\(UUID().uuidString)")))
        let files = LaunchFiles(defaults: launch, testHost: false, drafts: root.appendingPathComponent("Drafts"),
                                results: root.appendingPathComponent("results.json"), lastTab: root.appendingPathComponent("LastTab"))
        #expect(AppModel(prefs: prefs, connect: true, files: files).share.isOn == arguments.isEmpty)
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

    /// Require Face ID: the list has no names, also none kept from before, and an item shared then
    /// waits under the cover, asks who gets it, and goes there and nowhere else.
    @Test func whatIsSharedWithoutNamesWaitsForTheLockAndThenForAChoice() async throws {
        let (intake, compose) = launch { [key] row in .here(.init(server: key.server, session: "s", block: row.block)) }
        let here = row()
        intake.machines = { [key] in [.init(id: key.server.uuidString, name: "desk", rows: [here])] }
        await intake.write().value
        #expect(box.targets()?.rows.count == 1)
        intake.redacts = { true }
        intake.machines = { [key] in [.init(id: key.server.uuidString, name: "desk", rows: nil)] }
        await intake.write().value
        #expect(box.targets()?.rows == [] && box.targets()?.picksInApp == true)

        let id = UUID(), folder = try box.begin(id)
        try box.commit(SharedItem(id: id, made: Date(), target: nil, text: "see this"), in: folder)
        var asked: [SharedItem] = [], held: (@MainActor () -> Void)?
        intake.ask = { asked.append($0) }
        intake.whenOpen = { held = $0 }
        intake.machines = { [key] in [.init(id: key.server.uuidString, name: "desk", rows: [here])] }
        intake.look()
        intake.check()
        await done(intake)
        #expect(said.isEmpty && intake.waiting.isEmpty && compose.slots.count == 0, "nothing under the cover")
        intake.whenOpen = { $0() }
        #expect(held != nil)
        held?()
        await done(intake)
        #expect(said.map(\.text) == ["The text waits: choose where it goes."] && box.items().count == 1)
        said.first?.action?.run()
        #expect(asked.map(\.id) == [id])
        #expect(await intake.pick(row("c"), for: id))
        await done(intake)
        #expect(compose.slots.slot(for: .init(server: key.server, session: "s", block: "c")).text == "see this" && box.items().isEmpty)
    }

    /// The list without names can't be written: the one with names goes, or the app knows that it stays.
    @Test func namesDontStayWhenTheListCantBeWritten() async throws {
        let (intake, _) = launch { _ in .unknown }
        let here = row(), folder = root.appendingPathComponent("share"), list = folder.appendingPathComponent("targets.json")
        intake.machines = { [key] in [.init(id: key.server.uuidString, name: "desk", rows: [here])] }
        await intake.write().value
        intake.redacts = { true }
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        await intake.write().value
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(intake.namesLeft && box.targets()?.rows.count == 1)
        // A folder in its place can be removed and not written over.
        try files.removeItem(at: list)
        try files.createDirectory(at: list.appendingPathComponent("x"), withIntermediateDirectories: true)
        await intake.write().value
        #expect(!intake.namesLeft && !files.fileExists(atPath: list.path))
        await intake.write().value
        #expect(box.targets()?.picksInApp == true)
    }

    /// The cover came while the item was read and written: it joins the draft, and is told of, only
    /// once the cover is gone.
    @Test func anItemUnderWayWaitsForTheCoverToGo() async throws {
        let item = try share("see this")
        let (intake, compose) = launch { [key] _ in .here(key) }
        var covered = false, asked = 0, held: [@MainActor () -> Void] = []
        intake.whenOpen = { if covered { held.append($0) } else { $0() } }
        intake.place = { [key] _, _ in
            asked += 1
            if asked == 1 { covered = true }
            return .here(key)
        }
        intake.look()
        await eventually { !held.isEmpty }
        intake.check()
        let slot = compose.slots.slot(for: key)
        #expect(held.count == 1 && slot.text.isEmpty && said.isEmpty && box.items() == [item])
        // It goes, and is back before the notice.
        slot.shown = { covered = true }
        covered = false
        held.first?()
        await eventually { held.count >= 2 }
        #expect(held.count == 2 && slot.text == "see this" && said.isEmpty)
        slot.shown = nil
        covered = false
        held.last?()
        await done(intake)
        #expect(said.map(\.text) == ["The text is in Claude's draft."])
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

    /// An agent that only works on writes nothing; a new name or process does.
    @Test func theListIsWrittenWhenItShowsSomethingElse() async throws {
        let root = root, files = ShareFiles { ShareBox(directory: root) }, start = Date(timeIntervalSince1970: 1_800_000_000)
        var row = self.row()
        func write(_ number: Int, after seconds: TimeInterval) async -> TimeInterval? {
            await files.write([.init(id: key.server.uuidString, name: "desk", rows: [row])], recent: [], number: number, always: false,
                              now: start.addingTimeInterval(seconds))
            return box.targets()?.asOf.timeIntervalSince(start)
        }
        #expect(await write(1, after: 0) == 0)
        #expect(await write(2, after: 10) == 0)
        row.place = "s › renamed"
        #expect(await write(3, after: 20) == 20)
        row.pid = 9
        #expect(await write(4, after: 30) == 30)
        #expect(await write(5, after: 100) == 100, "so its age stays true")
    }
}
