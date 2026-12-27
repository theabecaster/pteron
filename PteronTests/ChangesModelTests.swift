import Foundation
import RexKit
import Testing
@testable import Pteron

/// The Changes sheet's model against replies in the wire format, given by hand so that a test
/// decides when each one comes.
@MainActor
struct ChangesModelTests {
    final class Beacon {
        struct Asked {
            var action: String
            var args: JSONObject
            var reply: CheckedContinuation<Result<JSONObject, HelperFailure>?, Never>
        }
        var asked: [Asked] = []
        var count = 0
        var online = true

        func send(_ action: String, _ args: JSONObject) async -> Result<JSONObject, HelperFailure>? {
            count += 1
            return await withCheckedContinuation { asked.append(Asked(action: action, args: args, reply: $0)) }
        }

        /// Waits for the next question and answers it.
        @discardableResult
        func answer(_ action: String, _ result: Result<JSONObject, HelperFailure>?) async throws -> JSONObject {
            try #require(await Hosted.settle { !self.asked.isEmpty })
            let a = asked.removeFirst()
            #expect(a.action == action)
            a.reply.resume(returning: result)
            return a.args
        }
        @discardableResult
        func list(_ o: JSONObject) async throws -> JSONObject { try await answer(ChangeList.action, .success(o)) }
        @discardableResult
        func diff(_ o: JSONObject) async throws -> JSONObject { try await answer(FileDiff.action, .success(o)) }
        func fail(_ action: String, _ code: String, _ message: String = "") async throws {
            try await answer(action, .failure(HelperFailure(code: code, message: message)))
        }
    }

    static func list(_ paths: [String], total: Int? = nil, next: Int? = nil, id: String = "l", comparison: String = "c", scope: String = "uncommitted") -> JSONObject {
        ["root": "/w/app", "branch": "fix", "base": ["name": "main"] as JSONObject, "scope": scope, "comparison": comparison, "list": id,
         "files": paths.map { ["path": $0, "kind": "modified", "added": 1, "removed": 0] as JSONObject },
         "total": total ?? paths.count, "added": 1, "removed": 0, "next": next as Any? ?? NSNull(), "truncated": false, "untracked": true,
         "submodules": [String]()]
    }

    static func diff(_ path: String, _ lines: [String] = [" a", "+b", " c"], stamp: String = "1") -> JSONObject {
        let old = lines.filter { !$0.hasPrefix("+") }.count, new = lines.filter { !$0.hasPrefix("-") }.count
        return ["path": path, "kind": "modified", "patch": "@@ -1,\(old) +1,\(new) @@\n" + lines.map { $0 + "\n" }.joined(), "stamp": stamp,
                "truncated": false, "inexact": false, "binary": false, "large": false]
    }

    private func make() -> (ChangesModel, Beacon) {
        let beacon = Beacon()
        let channel = ChangesChannel { await beacon.send($0, $1) }
        channel.pause = .milliseconds(5)
        return (ChangesModel(computer: "studio", channel: channel, pane: { ("s", "b") }, facts: { .init(online: beacon.online, paneOpen: true) }), beacon)
    }

    private func loaded(_ paths: [String]) async throws -> (ChangesModel, Beacon) {
        let (m, beacon) = make()
        m.load()
        try await beacon.list(Self.list(paths))
        try #require(await Hosted.settle { m.listPhase == .ready })
        return (m, beacon)
    }

    @Test func thePagesOfAListFollowEachOther() async throws {
        let (m, beacon) = make()
        m.load()
        #expect(try await beacon.list(Self.list(["a", "b"], total: 3, next: 2)).str("scope") == "uncommitted")
        let more = try await beacon.list(Self.list(["c"], total: 3))
        #expect(more.int("offset") == 2 && more.str("list") == "l")
        #expect(await Hosted.settle { m.list?.files.map(\.path) == ["a", "b", "c"] })
        #expect(m.base == "main" && beacon.asked.isEmpty)
    }

    @Test func aListThatChangedBetweenItsPagesIsReadAgainAndNeverShrinksMeanwhile() async throws {
        let (m, beacon) = make()
        m.load()
        try await beacon.list(Self.list(["a", "b"], total: 3, next: 2))
        try await beacon.fail(ChangeList.action, "stale")
        try await beacon.list(Self.list(["x"], total: 3, next: 1, id: "l2"))
        #expect(await Hosted.settle { !beacon.asked.isEmpty })
        #expect(m.list?.files.map(\.path) == ["a", "b"])
        try await beacon.list(Self.list(["y", "z"], total: 3, id: "l2"))
        #expect(await Hosted.settle { m.list?.files.map(\.path) == ["x", "y", "z"] })
    }

    @Test func aLateAnswerIsDropped() async throws {
        let (m, beacon) = try await loaded(["a", "b"])
        let files = try #require(m.list).files
        m.open(files[0])
        #expect(await Hosted.settle { beacon.asked.count == 1 })
        m.open(files[1])
        try await beacon.diff(Self.diff("a"))
        #expect(try await beacon.diff(Self.diff("b", stamp: "2")).str("path") == "b")
        #expect(await Hosted.settle { m.diff?.path == "b" })
        #expect(m.file?.path == "b")
    }

    @Test func onlyTheNewestWaitingQuestionIsAsked() async throws {
        let (m, beacon) = try await loaded(["a", "b", "c"])
        let files = try #require(m.list).files
        for f in files {
            m.open(f)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(beacon.asked.count == 1, "one question at a time")
        try await beacon.diff(Self.diff("a"))
        #expect(try await beacon.diff(Self.diff("c")).str("path") == "c", "b was passed over")
        #expect(await Hosted.settle { m.diff?.path == "c" })
        #expect(beacon.count == 3)
    }

    @Test func aStaleFileIsAskedForInTheNewComparison() async throws {
        let (m, beacon) = try await loaded(["a"])
        m.open(try #require(m.list?.files.first))
        try await beacon.fail(FileDiff.action, "stale")
        try await beacon.list(Self.list(["a"], comparison: "c2"))
        #expect(try await beacon.diff(Self.diff("a")).str("comparison") == "c2")
        #expect(await Hosted.settle { m.filePhase == .ready })
    }

    @Test func aFileWithoutChangesSaysSoAndTheListIsReadAgain() async throws {
        let (m, beacon) = try await loaded(["a", "b"])
        m.open(try #require(m.list?.files.first))
        try await beacon.fail(FileDiff.action, "gone")
        #expect(await Hosted.settle { m.filePhase == .failed(.computer(.gone)) })
        try await beacon.list(Self.list(["b"]))
        #expect(await Hosted.settle { m.list?.files.map(\.path) == ["b"] })
    }

    @Test func aLostConnectionEndsTheWaitAndKeepsWhatWasRead() async throws {
        let (m, beacon) = try await loaded(["a", "b"])
        let files = try #require(m.list).files
        m.open(files[0])
        try await beacon.diff(Self.diff("a"))
        #expect(await Hosted.settle { m.filePhase == .ready })
        m.open(files[0])
        try await beacon.answer(FileDiff.action, nil)
        #expect(await Hosted.settle { m.filePhase == .failed(.lost) })
        #expect(m.diff?.path == "a" && m.list?.files.count == 2)
        m.reconnected()
        try await beacon.diff(Self.diff("a", stamp: "2"))
        #expect(await Hosted.settle { m.filePhase == .ready && m.diff?.stamp == "2" })
    }

    @Test func aQuestionNobodyAnswersEnds() async throws {
        let (m, beacon) = make()
        m.channel.limit = .milliseconds(50)
        m.load()
        #expect(await Hosted.settle { m.listPhase == .failed(.lost) })
        beacon.asked.removeFirst().reply.resume(returning: .success(Self.list(["late"])))
        try await Task.sleep(for: .milliseconds(30))
        #expect(m.list == nil)
    }

    @Test func aBusyComputerIsAskedAgainAndNotForever() async throws {
        let (m, beacon) = make()
        m.load()
        try await beacon.fail(ChangeList.action, "busy")
        try await beacon.list(Self.list(["a"]))
        #expect(await Hosted.settle { m.listPhase == .ready })
        m.load()
        for _ in 0..<ChangesChannel.tries { try await beacon.fail(ChangeList.action, "busy") }
        #expect(await Hosted.settle { m.listPhase == .failed(.computer(.busy)) })
        #expect(m.list?.files.count == 1)
    }

    @Test func anotherFilesLinesNeverShow() async throws {
        let (m, beacon) = try await loaded(["caf\u{e9}"])
        m.open(try #require(m.list?.files.first))
        try await beacon.diff(Self.diff("cafe\u{301}"))
        #expect(await Hosted.settle { m.filePhase == .failed(.unreadable) })
        #expect(m.diff == nil)
    }

    @Test func thePreviousAndNextFileSkipWhatDoesNotOpen() async throws {
        let (m, beacon) = make()
        m.load()
        var o = Self.list(["a", "b", "c"])
        o["files"] = [["path": "a", "kind": "modified"], ["path": "b", "kind": "repository"], ["path": "c", "kind": "new"]] as [JSONObject]
        try await beacon.list(o)
        try #require(await Hosted.settle { m.listPhase == .ready })
        m.open(try #require(m.list?.files.first))
        #expect(m.neighbor(1)?.path == "c" && m.neighbor(-1) == nil)
        beacon.asked.first?.reply.resume(returning: nil)
    }

    @Test func eachRefusalHasItsWords() {
        #expect(ChangesProblem(HelperFailure(code: "not_supported", message: "")) == .outdated)
        #expect(ChangesProblem(HelperFailure(code: "failed", message: "This repository uses files outside its own folder, so its changes can't be read.")) == .outside)
        #expect(ChangesProblem(HelperFailure(code: "failed", message: "This repository is a partial clone. Reading")) == .partialClone)
        #expect(ChangesProblem(HelperFailure(code: "new_code", message: "")) == .lost)
        #expect(ProcessNames.isRemoteWrapper(#"C:\Windows\System32\OpenSSH\ssh.exe"#) && !ProcessNames.isRemoteWrapper("claude.exe"))
    }
}
