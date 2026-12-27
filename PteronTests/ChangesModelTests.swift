import Foundation
import RexKit
import Testing
@testable import Pteron

/// The Changes sheet's model against replies in the wire format, given by hand so that a test
/// decides when each one comes.
@MainActor
struct ChangesModelTests {
    /// An answer, on its way through a continuation.
    // `@unchecked`: it is an immutable JSON value.
    struct Reply: @unchecked Sendable {
        var value: Result<JSONObject, HelperFailure>?
    }

    @MainActor
    final class Beacon {
        struct Asked {
            var action: String
            var args: JSONObject
            var reply: CheckedContinuation<Reply, Never>
        }
        var asked: [Asked] = []
        var count = 0
        var agent: FrontProgram? = FrontProgram(pid: 7, name: "claude")

        func send(_ action: String, _ args: JSONObject) async -> Result<JSONObject, HelperFailure>? {
            count += 1
            return await withCheckedContinuation { asked.append(Asked(action: action, args: args, reply: $0)) }.value
        }

        /// Waits for the next question and answers it.
        @discardableResult
        func answer(_ action: String, _ result: Result<JSONObject, HelperFailure>?) async throws -> JSONObject {
            try #require(await Hosted.settle { !self.asked.isEmpty })
            let a = asked.removeFirst()
            #expect(a.action == action)
            a.reply.resume(returning: Reply(value: result))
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

    private func make(review: ChangesReview = ChangesReview()) -> (ChangesModel, Beacon) {
        let beacon = Beacon()
        let channel = ChangesChannel { await beacon.send($0, $1) }
        channel.pause = .milliseconds(5)
        channel.grace = .seconds(30)
        let m = ChangesModel(computer: "studio", channel: channel, review: review, pane: { ("s", "b") },
                             facts: { .init(online: true, paneOpen: true, agentKnown: true, agent: beacon.agent) })
        return (m, beacon)
    }

    private func loaded(_ paths: [String], review: ChangesReview = ChangesReview()) async throws -> (ChangesModel, Beacon) {
        let (m, beacon) = make(review: review)
        m.load()
        try await beacon.list(Self.list(paths))
        try #require(await Hosted.settle { m.listPhase == .ready })
        return (m, beacon)
    }

    /// The sample's replies are read as strictly as a computer's.
    @Test func everyFileOfTheSampleOpens() async throws {
        let list = try #require(ChangeList(try await ChangesDemo.answer(ChangeList.action, ["scope": "uncommitted"]).get()))
        #expect(list.files.compactMap(\.added).reduce(0, +) == list.added && list.files.compactMap(\.removed).reduce(0, +) == list.removed)
        for file in list.files {
            let args = try #require(FileDiff.arguments(file, in: list))
            let diff = try #require(FileDiff(try await ChangesDemo.answer(FileDiff.action, args).get()), "\(file.path)")
            #expect(diff.diff.lines.count { $0.kind == .added } == file.added ?? 0)
            #expect(diff.diff.lines.count { $0.kind == .removed } == file.removed ?? 0)
        }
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
        beacon.asked.removeFirst().reply.resume(returning: Reply(value: .success(Self.list(["late"]))))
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
        beacon.asked.first?.reply.resume(returning: Reply(value: nil))
    }

    // MARK: Comments

    private func open(_ m: ChangesModel, _ beacon: Beacon, _ path: String, _ lines: [String] = [" a", "+b", " c"], stamp: String = "1") async throws {
        m.open(try #require(m.list?.files.first { $0.path == path }))
        try await beacon.diff(Self.diff(path, lines, stamp: stamp))
        try #require(await Hosted.settle { m.filePhase == .ready })
    }

    private func comment(_ m: ChangesModel, _ rows: ClosedRange<Int>, _ text: String) {
        m.select(rows)
        m.write(text)
        m.finishComment()
    }

    @Test func aStrayTapNeverMovesACommentWithText() async throws {
        let (m, beacon) = try await loaded(["a"])
        try await open(m, beacon, "a")
        m.select(1...1)
        m.select(2...2)
        #expect(m.selection == 2...2, "nothing is written yet")
        m.write("Why?")
        m.select(3...3)
        m.select(nil)
        #expect(m.selection == 2...2 && m.unfinished?.entry.comment.text == "Why?")
        m.finishComment()
        #expect(m.comments.map(\.comment.text) == ["Why?"] && m.selection == nil)
    }

    @Test func commentsAndAHalfWrittenOneOutliveTheSheet() async throws {
        let review = ChangesReview()
        let (m, beacon) = try await loaded(["a"], review: review)
        try await open(m, beacon, "a")
        comment(m, 1...1, "First.")
        m.select(2...2)
        m.write("Half")
        m.stop()
        let (again, beacon2) = try await loaded(["a"], review: review)
        #expect(again.comments.count == 1)
        try await open(again, beacon2, "a", ["+new", " a", "+b", " c"], stamp: "2")
        #expect(again.unfinished?.entry.comment.text == "Half")
        #expect(again.selection == 3...3, "it moved with its line")
    }

    @Test func aCommentWhoseLinesChangedStaysOutUntilItIsKept() async throws {
        let (m, beacon) = try await loaded(["a"])
        var added: [String] = []
        m.add = { text, _ in
            added.append(text)
            return .added
        }
        try await open(m, beacon, "a")
        comment(m, 2...2, "Rename it.")
        m.handOver()
        try await beacon.diff(Self.diff("a", [" a", "+other", " c"], stamp: "2"))
        #expect(await Hosted.settle { m.showsChanged })
        #expect(added.isEmpty && m.comments.first?.comment.state == .changed(now: "2"))
        m.review.keep(try #require(m.comments.first).id)
        m.handOver()
        try await beacon.diff(Self.diff("a", [" a", "+other", " c"], stamp: "2"))
        #expect(await Hosted.settle { added.count == 1 })
        #expect(added.first == "Comments on the changes in /w/app:\n\n1. a:2 (+), changed since\n> b\nRename it.")
        #expect(m.comments.isEmpty)
    }

    @Test func nothingGoesWhenAFileCannotBeRead() async throws {
        let (m, beacon) = try await loaded(["a"])
        var said: [String] = []
        m.say = { said.append($0) }
        m.add = { _, _ in
            Issue.record("nothing may be added")
            return .added
        }
        try await open(m, beacon, "a")
        comment(m, 2...2, "Why?")
        m.handOver()
        try await beacon.answer(FileDiff.action, nil)
        #expect(await Hosted.settle { !said.isEmpty })
        #expect(m.comments.count == 1 && !m.isHanding)
    }

    @Test func commentsGoToTheAgentTheyWereMadeForOrToNobody() async throws {
        let (m, beacon) = try await loaded(["a"])
        var copied: [String] = [], added = 0
        m.copy = { copied.append($0) }
        m.add = { _, _ in
            added += 1
            return .added
        }
        try await open(m, beacon, "a")
        comment(m, 2...2, "Why?")
        // It is replaced while the files are read again.
        m.handOver()
        #expect(await Hosted.settle { !beacon.asked.isEmpty })
        beacon.agent = FrontProgram(pid: 8, name: "claude")
        try await beacon.diff(Self.diff("a"))
        #expect(await Hosted.settle { !m.isHanding })
        #expect(added == 0 && m.comments.count == 1 && !m.reachesAgent)
        m.handOver()
        try await beacon.diff(Self.diff("a"))
        #expect(await Hosted.settle { copied.count == 1 })
        #expect(added == 0 && m.comments.count == 1, "a copy takes nothing away")
    }

    /// The pane works in another repository, which has a file of that name too: the lines of the old
    /// one are gone from the screen with its list, so nobody can comment on them for the new one.
    @Test(arguments: [true, false])
    func anotherRepositorysFileIsNotTakenForThisOne(handingOver: Bool) async throws {
        let (m, beacon) = try await loaded(["a"])
        try await open(m, beacon, "a")
        comment(m, 2...2, "Why?")
        if handingOver { m.handOver() } else { m.open(try #require(m.file)) }
        try await beacon.fail(FileDiff.action, "stale")
        var other = Self.list(["a", "b"])
        other["root"] = "/w/other"
        try await beacon.list(other)
        try await beacon.list(other)
        #expect(await Hosted.settle { m.list?.root == "/w/other" })
        #expect(m.comments.isEmpty, "they stay with their repository")
        #expect(m.diff == nil && m.filePhase == .failed(.moved) && m.neighbor(1) == nil)
        comment(m, 2...2, "For whom?")
        #expect(m.comments.isEmpty && m.unfinished == nil)
        // From the new list it is a file like any other.
        try await open(m, beacon, "a")
        comment(m, 2...2, "Here.")
        #expect(m.comments.map(\.comment.text) == ["Here."])
    }

    /// Nobody knew an agent when the comment was written: the one that comes later is not it.
    @Test func commentsWrittenWithNoAgentAreOnlyCopied() async throws {
        let (m, beacon) = try await loaded(["a"])
        var copied = 0
        m.copy = { _ in copied += 1 }
        m.add = { _, _ in
            Issue.record("it is for nobody")
            return .added
        }
        try await open(m, beacon, "a")
        let agent = beacon.agent
        beacon.agent = nil
        comment(m, 2...2, "Why?")
        beacon.agent = agent
        #expect(!m.reachesAgent && ChangesCopy.onlyCopied(m.comments, now: agent) != nil && ChangesCopy.onlyCopied(m.comments, now: nil) == nil)
        m.handOver()
        try await beacon.diff(Self.diff("a"))
        #expect(await Hosted.settle { copied == 1 })
        // The next one is for whoever is there when it starts, not when it is saved.
        m.review.remove(Set(m.comments.map(\.id)))
        m.select(2...2)
        #expect(m.review.saved == nil, "lines alone are no comment")
        m.write("Again")
        let codex = FrontProgram(pid: 8, name: "codex")
        beacon.agent = codex
        m.write("Again.")
        m.finishComment()
        #expect(m.comments.map(\.agent) == [agent] && !m.reachesAgent && ChangesCopy.onlyCopied(m.comments, now: codex) == ChangesCopy.agentGone)
        // One for each of two agents: neither gets the other's.
        comment(m, 3...3, "For codex.")
        #expect(!m.reachesAgent && ChangesCopy.onlyCopied(m.comments, now: codex) != nil)
        beacon.agent = agent
        #expect(!m.reachesAgent)
    }

    /// A saved comment that is being changed: neither text goes before the person decides, and
    /// taking the comment out takes the change along.
    @Test func anOpenChangeNeverBringsACommentBack() async throws {
        let (m, beacon) = try await loaded(["a"])
        var said: [String] = [], added: [String] = []
        m.say = { said.append($0) }
        m.add = { text, _ in
            added.append(text)
            return .added
        }
        try await open(m, beacon, "a")
        comment(m, 2...2, "First.")
        let id = try #require(m.comments.first).id
        m.edit(id)
        m.write("Second.")
        m.closeFile()
        m.handOver()
        #expect(said.count == 1 && !m.isHanding && beacon.asked.isEmpty)
        // The same when the change starts while the files are read.
        try await open(m, beacon, "a")
        m.cancelComment()
        m.handOver()
        try #require(await Hosted.settle { !beacon.asked.isEmpty })
        m.edit(id)
        m.write("Third.")
        try await beacon.diff(Self.diff("a"))
        #expect(await Hosted.settle { said.count == 2 && !m.isHanding })
        #expect(added.isEmpty && m.unfinished?.entry.comment.text == "Third.")
        m.finishComment()
        // Opened and not changed: that is no reason to wait.
        m.edit(id)
        m.handOver()
        try await beacon.diff(Self.diff("a"))
        #expect(await Hosted.settle { added.count == 1 })
        #expect(added.first?.hasSuffix("Third.") == true && m.comments.isEmpty && m.unfinished == nil)
        m.finishComment()
        #expect(m.comments.isEmpty)
        // Deleted under "Changed Lines".
        comment(m, 2...2, "Fourth.")
        let last = try #require(m.comments.first).id
        m.edit(last)
        m.write("Fifth.")
        m.review.remove([last])
        m.finishComment()
        #expect(m.comments.isEmpty && m.unfinished == nil && m.review.saved == nil)
    }

    /// The file with the open change left the list: nobody can get to that change, so it is kept as
    /// the comment's text, and the comment is marked.
    @Test func anOpenChangeInAFileThatIsGoneIsMarked() async throws {
        let (m, beacon) = try await loaded(["a"])
        try await open(m, beacon, "a")
        comment(m, 2...2, "First.")
        m.edit(try #require(m.comments.first).id)
        m.write("Second.")
        m.closeFile()
        m.load()
        try await beacon.list(Self.list([]))
        #expect(await Hosted.settle { m.list?.total == 0 })
        m.handOver()
        try await beacon.fail(FileDiff.action, "gone")
        #expect(await Hosted.settle { m.showsChanged })
        #expect(m.comments.map(\.comment.text) == ["Second."] && m.comments.first?.comment.isSent == false)
        try await beacon.list(Self.list([]))
    }

    @Test func aFileThatIsGoneAtTheHandOverSaysSo() async throws {
        let (m, beacon) = try await loaded(["a"])
        try await open(m, beacon, "a")
        comment(m, 2...2, "Why?")
        m.handOver()
        try await beacon.fail(FileDiff.action, "gone")
        #expect(await Hosted.settle { m.showsChanged })
        #expect(m.diff == nil && m.filePhase == .failed(.computer(.gone)))
        #expect(m.comments.first?.comment.state == .changed(now: nil))
        try await beacon.list(Self.list([]))
    }

    /// The button is there while another file is on its way: that file still comes.
    @Test func aHandOverDoesNotLeaveAnotherFileWaiting() async throws {
        let (m, beacon) = try await loaded(["a", "b"])
        try await open(m, beacon, "a")
        comment(m, 2...2, "Why?")
        m.open(try #require(m.neighbor(1)))
        try #require(await Hosted.settle { beacon.asked.count == 1 })
        m.handOver()
        try await beacon.diff(Self.diff("b"))
        try await beacon.diff(Self.diff("a"))
        try await beacon.diff(Self.diff("b", stamp: "2"))
        #expect(await Hosted.settle { m.filePhase == .ready && m.diff?.path == "b" })
    }

    // MARK: The computer's turns

    /// Closed over a question that is never answered: the next sheet gets its turn all the same.
    @Test func aClosedSheetLetsGoOfItsQuestion() async throws {
        let (m, beacon) = make()
        m.channel.grace = .milliseconds(20)
        m.load()
        try #require(await Hosted.settle { beacon.asked.count == 1 })
        let never = beacon.asked.removeFirst()
        m.stop()
        let next = ChangesModel(computer: "studio", channel: m.channel, review: m.review, pane: { ("s", "b") }, facts: m.facts)
        next.load()
        try await beacon.list(Self.list(["a"]))
        #expect(await Hosted.settle { next.listPhase == .ready })
        never.reply.resume(returning: Reply(value: .success(Self.list(["late"]))))
        try await Task.sleep(for: .milliseconds(20))
        #expect(m.list == nil && next.list?.files.map(\.path) == ["a"])
    }

    /// A question that waits for its turn ends as its sheet closes, not when the turn comes.
    @Test func aClosedSheetLeavesTheLine() async throws {
        let (m, beacon) = make()
        m.load()
        try #require(await Hosted.settle { beacon.asked.count == 1 })
        let waits = Task { await m.channel.ask(ChangeList.action, [:]) == nil }
        try await Task.sleep(for: .milliseconds(20))
        waits.cancel()
        #expect(await waits.value)
        #expect(beacon.asked.count == 1, "the first is still out")
        beacon.asked.removeFirst().reply.resume(returning: Reply(value: nil))
    }

    /// Two panes of one computer: neither takes the other's turn away.
    @Test func twoSheetsOfAComputerBothGetTheirAnswers() async throws {
        let (first, beacon) = make()
        let others = (0..<2).map { _ in
            ChangesModel(computer: "studio", channel: first.channel, review: ChangesReview(), pane: { ("s", "c") }, facts: first.facts)
        }
        for m in [first] + others {
            m.load()
            try await Task.sleep(for: .milliseconds(20))
        }
        for m in [first] + others {
            #expect(beacon.asked.count <= 1, "one question at a time")
            try await beacon.list(Self.list(["a"]))
            #expect(await Hosted.settle { m.listPhase == .ready })
        }
    }

    @Test func anEmptyListSaysWhatItLeavesOut() throws {
        func read(_ change: (inout JSONObject) -> Void) throws -> ChangeList {
            var o = Self.list([])
            change(&o)
            return try #require(ChangeList(o))
        }
        let whole = try read { _ in }, cut = [try read { $0["untracked"] = false }, try read { $0["submodules"] = ["vendor/x"] }]
        #expect(ChangesCopy.left(whole).isEmpty && ChangesCopy.empty(whole) == "No uncommitted changes.")
        for list in cut { #expect(ChangesCopy.left(list).count == 1 && ChangesCopy.empty(list) != ChangesCopy.empty(whole)) }
    }

    @Test func eachRefusalHasItsWords() {
        #expect(ChangesProblem(HelperFailure(code: "not_supported", message: "")) == .outdated)
        #expect(ChangesProblem(HelperFailure(code: "failed", message: "This repository uses files outside its own folder, so its changes can't be read.")) == .outside)
        #expect(ChangesProblem(HelperFailure(code: "failed", message: "This repository is a partial clone. Reading")) == .partialClone)
        #expect(ChangesProblem(HelperFailure(code: "new_code", message: "")) == .lost)
        #expect(ProcessNames.isRemoteWrapper(#"C:\Windows\System32\OpenSSH\ssh.exe"#) && !ProcessNames.isRemoteWrapper("claude.exe"))
    }
}
