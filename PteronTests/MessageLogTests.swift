import Foundation
import GlanceModel
import RexKit
import Testing
@testable import Pteron

/// Recent Messages: what is listed, for how long, and on disk (docs/terminal.md, Recent Messages).
@MainActor
struct MessageLogTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("messages-\(UUID().uuidString)")
    private let server = UUID()
    private let now = Date()

    private func log(_ texts: [String]) -> MessageLog {
        var log = MessageLog()
        for t in texts { log.add(t, server: server, now: now) }
        return log
    }

    private func keep(_ log: inout MessageLog, _ row: Int) -> Bool { log.keep(log.recent[row].id) }

    @Test func theSameTextMovesUpAndMakesNoSecondRow() {
        var log = log(["a", "b", "a"])
        #expect(log.recent.map(\.text) == ["a", "b"])
        let both = [keep(&log, 1), keep(&log, 0)]
        #expect(both == [true, true])
        log.add("b", server: server, now: now)
        #expect(log.kept.map(\.text) == ["b", "a"] && log.recent.isEmpty)
    }

    @Test func itHasLimitsAndAKeptOneNeverMakesRoom() {
        var log = log((0..<25).map { "\($0)" })
        #expect(log.recent.map(\.text) == (5..<25).reversed().map { "\($0)" })
        for i in 0..<MessageLog.keptLimit {
            log.add("k\(i)", server: server, now: now)
            let fits = keep(&log, 0)
            #expect(fits)
        }
        let kept = log.kept
        let more = keep(&log, 0)
        #expect(!more)
        #expect(log.kept == kept)
        log.clearRecent()
        #expect(log.kept == kept && log.recent.isEmpty)
    }

    @Test func aLargeOrEmptyTextIsNotListed() {
        let fits = String(repeating: "é", count: MessageLog.sizeLimit / 2)
        #expect(log([fits]).recent.map(\.text) == [fits])
        #expect(log([fits + "x", "", " \n"]).isEmpty)
        #expect(log(["x" + String(repeating: " ", count: MessageLog.sizeLimit)]).isEmpty, "its spaces count")
    }

    @Test func theTextIsKeptExactlyAsSent() {
        let code = "    if x {\n\t}\n\n"
        #expect(log([code]).recent.map(\.text) == [code])
        #expect(log([code, "if x {\n\t}"]).recent.count == 2)
    }

    @Test func recentOnesGoAfterSevenDaysAndWithTheirComputer() {
        var log = log(["kept", "old", "removed", "fresh"])
        let fits = keep(&log, 3)
        #expect(fits)
        log.delete(log.recent[1].id)
        let other = UUID()
        log.add("removed", server: other, now: now)
        log.add("fresh", server: server, now: now + 60)
        log.expire(now: now + MessageLog.life + 30, servers: nil)
        #expect(log.kept.map(\.text) == ["kept"] && log.recent.map(\.text) == ["fresh"])
        log.expire(now: now + MessageLog.life + 30, servers: [other])
        #expect(log.kept.map(\.text) == ["kept"] && log.recent.isEmpty, "a kept one stays")
        // Not kept any more: its days begin now, however long ago it was sent.
        log.dontKeep(log.kept[0].id, now: now + 100 * MessageLog.life)
        log.expire(now: now + 100 * MessageLog.life, servers: [server])
        #expect(log.recent.map(\.text) == ["kept"])
        // The clock was set back.
        log.expire(now: now, servers: nil)
        log.expire(now: now + MessageLog.life + 1, servers: nil)
        #expect(log.isEmpty)
    }

    /// Nothing typed for a shell or a password prompt, also where an agent's title or status is
    /// left over, nor for a program that isn't known to be an agent.
    @Test func onlyWhatAnAgentTakesIsListed() {
        func meta(_ program: String?, status: JSONObject? = nil) -> BlockMeta {
            var m = BlockMeta()
            m.foreground = program
            m.title = "✳ Claude Code"
            if let status { m.statuses = ["1": ProgramStatus(status)] }
            return m
        }
        let idle: JSONObject = ["state": "idle", "app": "claude"]
        #expect(MessageRule.lists(meta("claude")) && MessageRule.lists(meta("codex", status: idle)))
        for program in [nil, "", "zsh", "pwsh.exe", "ssh", "tmux", "sudo", "psql", "node", "python3"] {
            #expect(!MessageRule.lists(meta(program, status: idle)), "\(program ?? "nil")")
        }
        func waits(_ why: String?) -> BlockMeta {
            var status: JSONObject = ["state": "blocked", "app": "claude"]
            status["kind"] = why
            return meta("claude", status: status)
        }
        #expect(MessageRule.lists(waits("question")) && MessageRule.lists(waits("permission")))
        #expect(!MessageRule.lists(waits("auth")) && !MessageRule.lists(waits(nil)))
        var gone = meta("claude")
        gone.exited = true
        #expect(!MessageRule.lists(gone))
    }

    // MARK: On disk

    private var file: URL { folder.appendingPathComponent("messages.json") }

    private func relaunched() async -> RecentMessages {
        let next = RecentMessages(store: MessageStore(folder: folder), say: { _ in })
        next.load()
        await next.flush()
        return next
    }

    private func clean() { try? FileManager.default.removeItem(at: folder) }

    @Test func theListOutlivesTheAppAndIsLeftOutOfBackups() async throws {
        defer { clean() }
        let first = RecentMessages(store: MessageStore(folder: folder))
        first.sent("before the read", to: server)
        #expect(first.log.isEmpty)
        first.load()
        first.sent("a", to: server)
        await first.flush()
        first.change { log in _ = log.keep(log.recent[0].id) }
        await first.flush()
        let second = await relaunched()
        #expect(second.log == first.log && second.log.kept.count == 1 && second.log.recent.count == 1)
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        // Deleted here is deleted on disk; an empty list leaves no file.
        second.change { log in
            log.clearRecent()
            log.delete(log.kept[0].id)
        }
        await second.flush()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(await relaunched().log.isEmpty)
    }

    /// The drafts share the folder: neither store touches the other's file.
    @Test func theDraftsAndTheListLeaveEachOtherAlone() async throws {
        defer { clean() }
        let list = await relaunched()
        list.sent("a", to: server)
        await list.flush()
        let drafts = ComposeIntake(store: DraftStore(folder: folder), say: { _ in })
        drafts.load()
        drafts.slots.slot(for: .init(server: server, session: "s", block: "b")).text = "draft"
        await drafts.flush()
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["drafts.json", "messages.json"])
        #expect(await relaunched().log == list.log)
    }

    @Test func theSampleComputerAndTestLaunchesListNothing() async {
        defer { clean() }
        let list = await relaunched()
        list.sent("try", to: SampleComputer.id)
        await list.flush()
        #expect(list.log.isEmpty && !FileManager.default.fileExists(atPath: folder.path))
        let test = RecentMessages()
        test.sent("try", to: server)
        #expect(test.log.isEmpty)
    }

    /// Damaged, or a list this app can't have written. Its days begin as it is set aside, however
    /// old the file was.
    @Test func aFileThatCannotBeUnderstoodIsSetAsideForSevenDays() async throws {
        defer { clean() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func row(_ text: String, id: UUID = UUID()) -> String {
            #"{"id":"\#(id)","text":"\#(text)","sent":0,"server":"\#(server)"}"#
        }
        func list(kept: [String] = [], recent: [String] = []) -> String {
            #"{"version":1,"kept":[\#(kept.joined(separator: ","))],"recent":[\#(recent.joined(separator: ","))]}"#
        }
        let twice = UUID()
        for text in ["{ damaged", list(recent: [row(String(repeating: "x", count: MessageLog.sizeLimit + 1))]), list(recent: [row(" ")]),
                     list(kept: (0...MessageLog.keptLimit).map { row("\($0)") }), list(recent: (0...MessageLog.recentLimit).map { row("\($0)") }),
                     list(kept: [row("a", id: twice)], recent: [row("b", id: twice)])] {
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now - 9 * 24 * 3600], ofItemAtPath: file.path)
            let list = await relaunched()
            #expect(list.log.isEmpty)
            list.sent("a", to: server)
            await list.flush()
            #expect(await relaunched().log.recent.count == 1)
            let aside = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("messages-aside-") }
            #expect(aside.count == 1)
            let url = folder.appendingPathComponent(try #require(aside.first))
            #expect(try String(contentsOf: url, encoding: .utf8) == text)
            try FileManager.default.setAttributes([.modificationDate: now - MessageLog.life - 60], ofItemAtPath: url.path)
            _ = await relaunched()
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
        let sound = list(kept: [row("k")], recent: [row("r")])
        try Data(sound.utf8).write(to: file)
        #expect(await MessageStore(folder: folder).load() != .notOurs)
        #expect(await relaunched().log.kept.map(\.text) == ["k"])
    }

    /// A newer app's file, or one too large to be this app's, stays as it is: nothing is listed
    /// meanwhile, and nothing is said.
    @Test func aNewerAppsFileIsLeftAlone() async throws {
        defer { clean() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for data in [Data(#"{"version":2,"folders":[]}"#.utf8), Data(repeating: 0x20, count: MessageLog.fileLimit + 1)] {
            try data.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now - 9 * 24 * 3600], ofItemAtPath: file.path)
            var said: [String] = []
            for _ in 0..<2 {
                let list = RecentMessages(store: MessageStore(folder: folder), say: { said.append($0) })
                list.sent("early", to: server)
                list.load()
                await list.flush()
                list.sent("a", to: server)
                list.load()
                await list.flush()
                #expect(list.log.isEmpty && said.isEmpty)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["messages.json"])
            #expect(try Data(contentsOf: file) == data)
        }
    }

    @Test func theLargestListFitsItsFile() async throws {
        defer { clean() }
        let list = await relaunched()
        // The control character JSON writes as six bytes.
        for i in 0..<(MessageLog.keptLimit + MessageLog.recentLimit) {
            list.sent("\(i)".padding(toLength: MessageLog.sizeLimit, withPad: "\u{1}", startingAt: 0), to: server)
            if i < MessageLog.keptLimit { list.change { _ = keep(&$0, 0) } }
        }
        await list.flush()
        #expect(await relaunched().log == list.log && list.log.kept.count == MessageLog.keptLimit && list.log.recent.count == MessageLog.recentLimit)
    }

    /// A folder whose exclusion from backups failed once is excluded before the next write.
    @Test func aFolderThatIsThereIsLeftOutOfBackupsToo() async throws {
        defer { clean() }
        func excluded() throws -> Bool? {
            var url = folder
            url.removeAllCachedResourceValues()
            return try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        for drafts in [false, true] {
            clean()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            #expect(try excluded() != true)
            if drafts {
                let intake = ComposeIntake(store: DraftStore(folder: folder), say: { _ in })
                intake.load()
                intake.slots.slot(for: .init(server: server, session: "s", block: "b")).text = "draft"
                await intake.flush()
            } else {
                let list = await relaunched()
                list.sent("a", to: server)
                await list.flush()
            }
            #expect(try excluded() == true)
        }
    }

    // MARK: Launches

    /// The app as a launch with these arguments builds it, with the files of the person's own
    /// launches in place. Only the sample computer is in it, so to a launch that took them every
    /// real computer would look removed.
    @Test(arguments: [["sample": "web-app/filters"], ["autoOpen": "zz-none"], ["servers": "x"], ["boardDemo": "x"], ["simulateOffline": "noInternet"], [:]])
    func aTestLaunchLeavesThePersonsFilesAlone(_ arguments: [String: String]) async throws {
        defer { clean() }
        let list = await relaunched()
        list.sent("mine", to: server)
        list.sent("kept", to: server)
        list.change { log in _ = log.keep(log.recent[0].id) }
        await list.flush()
        let drafts = ComposeIntake(store: DraftStore(folder: folder), say: { _ in })
        drafts.load()
        await drafts.flush()
        drafts.slots.slot(for: .init(server: server, session: "s", block: "b")).text = "draft"
        await drafts.flush()
        let results = folder.appendingPathComponent("results.json")
        await SeenResultsStore(file: results).save([server: ComputerResults()])
        let glance = GlanceStore(directory: folder)
        try glance.write(ActionList(computers: [.init(id: server.uuidString, name: "Studio", actions: [("deploy", "Deploy")])], palette: .standard, previous: nil))
        let files = [file, folder.appendingPathComponent("drafts.json"), results, folder.appendingPathComponent("glance/actions.json")]
        let before = try files.map { try Data(contentsOf: $0) }

        func suite() throws -> UserDefaults {
            let name = "launch-\(UUID().uuidString)", d = try #require(UserDefaults(suiteName: name))
            d.removePersistentDomain(forName: name)
            return d
        }
        let launch = try suite(), prefs = Prefs(defaults: try suite())
        for (key, value) in arguments { launch.set(value, forKey: key) }
        prefs.sampleComputer = true
        let model = AppModel(prefs: prefs, connect: true, files: LaunchFiles(defaults: launch, testHost: false, drafts: folder, results: results,
                                                                                 lastTab: folder.appendingPathComponent("LastTab"), actions: { glance }))
        model.startServer = { _ in }
        model.sceneVisible()
        await model.compose.flush()
        await model.messages.flush()
        model.compose.prune()
        model.messages.tidy()
        model.messages.sent("more", to: server)
        await model.compose.flush()
        await model.messages.flush()
        await model.actionList.flush()
        if arguments.isEmpty {
            #expect(glance.actions()?.rows.isEmpty == true, "and the actions of a computer that is gone go")
            #expect(model.messages.log.kept.map(\.text) == ["kept"], "the person's own launch has them")
            #expect(try Data(contentsOf: files[0]) != before[0] && Data(contentsOf: files[1]) != before[1])
        } else {
            #expect(model.messages.log.isEmpty && model.compose.slots.count == 0)
            #expect(try files.map { try Data(contentsOf: $0) } == before)
        }
    }

    /// There and not readable (before the first unlock): never written over, and read later.
    @Test func aFileThatCannotBeReadIsNotWrittenOver() async throws {
        defer { clean() }
        let first = await relaunched()
        first.sent("a", to: server)
        await first.flush()
        let disk = FileManager.default
        try disk.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let second = await relaunched()
        second.sent("b", to: server)
        await second.flush()
        try disk.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        second.load()
        await second.flush()
        #expect(second.log.recent.map(\.text) == ["b", "a"])
        #expect(await relaunched().log == second.log)
    }

    /// A full disk is said once, and the list is written at the next return to the app.
    @Test func aFailedWriteIsSaidOnceAndTriedAgain() async throws {
        defer { clean() }
        var said: [String] = []
        let list = RecentMessages(store: MessageStore(folder: folder), say: { said.append($0) })
        list.load()
        await list.flush()
        // A file where the folder would be.
        try Data().write(to: folder)
        list.sent("a", to: server)
        await list.flush()
        list.sent("b", to: server)
        await list.flush()
        #expect(said == [Messages.messagesNotSaved])
        try FileManager.default.removeItem(at: folder)
        list.load()
        await list.flush()
        #expect(await relaunched().log.recent.map(\.text) == ["b", "a"])
    }
}
