import Foundation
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

    @Test func theSameTextMovesUpAndMakesNoSecondRow() {
        var log = log(["a", "b", " a\n"])
        #expect(log.recent.map(\.text) == ["a", "b"])
        #expect(log.keep(log.recent[1].id) && log.keep(log.recent[0].id))
        log.add("b", server: server, now: now)
        #expect(log.kept.map(\.text) == ["b", "a"] && log.recent.isEmpty)
    }

    @Test func itHasLimitsAndAKeptOneNeverMakesRoom() {
        var log = log((0..<25).map { "\($0)" })
        #expect(log.recent.map(\.text) == (5..<25).reversed().map { "\($0)" })
        for i in 0..<MessageLog.keptLimit {
            log.add("k\(i)", server: server, now: now)
            #expect(log.keep(log.recent[0].id))
        }
        let kept = log.kept
        #expect(!log.keep(log.recent[0].id))
        #expect(log.kept == kept)
        log.clearRecent()
        #expect(log.kept == kept && log.recent.isEmpty)
    }

    @Test func aLargeOrEmptyTextIsNotListed() {
        let fits = String(repeating: "é", count: MessageLog.sizeLimit / 2)
        #expect(log([fits]).recent.map(\.text) == [fits])
        #expect(log([fits + "x", "", " \n"]).isEmpty)
    }

    @Test func recentOnesGoAfterSevenDaysAndWithTheirComputer() {
        var log = log(["kept", "old", "removed", "fresh"])
        #expect(log.keep(log.recent[3].id))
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
    /// left over.
    @Test func onlyWhatAnAgentTakesIsListed() {
        func meta(_ program: String?, title: String? = nil, status: JSONObject? = nil) -> BlockMeta {
            var m = BlockMeta()
            m.foreground = program
            m.title = title
            if let status { m.statuses = ["1": ProgramStatus(status)] }
            return m
        }
        let idle: JSONObject = ["state": "idle", "app": "claude"]
        #expect(MessageRule.lists(meta("claude")))
        #expect(MessageRule.lists(meta("node", status: idle)))
        #expect(MessageRule.lists(meta(nil, status: idle)))
        for program in ["zsh", "bash", "pwsh.exe", "ssh", "tmux", "docker", "sudo", "su", "passwd"] {
            #expect(!MessageRule.lists(meta(program, title: "✳ Claude Code", status: idle)), "\(program)")
        }
        #expect(!MessageRule.lists(meta("psql", title: "✳ Claude Code")), "a title alone")
        #expect(!MessageRule.lists(meta(nil, title: "✳ Claude Code")))
        #expect(!MessageRule.lists(meta("claude", status: ["state": "blocked", "app": "claude", "kind": "auth"])))
        #expect(MessageRule.lists(meta("claude", status: ["state": "blocked", "app": "claude", "kind": "question"])))
        var gone = meta("claude")
        gone.exited = true
        #expect(!MessageRule.lists(gone) && !MessageRule.lists(nil) && !MessageRule.lists(meta("vim")))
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

    @Test func aFileThatCannotBeUnderstoodIsSetAsideForSevenDays() async throws {
        defer { clean() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for text in ["{ damaged", #"{"version":2,"kept":[],"recent":[]}"#] {
            try Data(text.utf8).write(to: file)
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
