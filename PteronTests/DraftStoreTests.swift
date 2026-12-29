import Foundation
import RexKit
import Testing
@testable import Pteron

/// Drafts on disk, and which of them go (docs/architecture.md, Drafts).
@MainActor
struct DraftStoreTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString)")
    private let key = TerminalHostPool.Key(server: UUID(), session: "s", block: "b")

    private func intake() -> ComposeIntake { ComposeIntake(store: DraftStore(folder: folder)) }

    /// The drafts a new launch of the app reads.
    private func relaunched() async -> ComposeIntake {
        let next = intake()
        next.load()
        await next.flush()
        return next
    }

    private func onDisk() throws -> String {
        try String(contentsOf: folder.appendingPathComponent("drafts.json"), encoding: .utf8)
    }

    private func files() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }

    private func clean() { try? FileManager.default.removeItem(at: folder) }

    @Test func aDraftAndItsItemsOutliveTheApp() async {
        defer { clean() }
        let first = await relaunched(), item = DraftItem(pieces: [.quote("a")])
        first.add(item, to: key, show: .quietly)
        await first.flush()
        let second = await relaunched()
        #expect(second.slots.slot(for: key).text == "> a\n\n")
        #expect(!second.slots.slot(for: key).open, "compose starts closed")
        second.add(item, to: key, show: .quietly)
        #expect(second.slots.slot(for: key).text == "> a\n\n", "an item handed over again")
    }

    // MARK: Comments on changes

    private static let agent = FrontProgram(pid: 7, name: "claude")

    /// A review with a comment on the second line of `a`, and one half written in `b`.
    private func write(_ review: ChangesReview, agent: FrontProgram? = Self.agent) throws -> ChangesReview.Place {
        let list = try #require(ChangeList(ChangesModelTests.list(["a", "b"]))), place = ChangesReview.Place(list)
        for (file, text) in zip(list.files, ["Why?", "Half"]) {
            let diff = try #require(FileDiff(ChangesModelTests.diff(file.path)))
            let c = try #require(ReviewComment(path: file.path, stamp: diff.stamp, diff: diff.diff, rows: 2...2, text: text))
            review.write(.init(entry: .init(comment: c, file: file), isNew: true), place, file: file.path, agent: agent)
        }
        review.finish(place, file: "a")
        return place
    }

    /// Nothing is in Compose yet: the comments are kept all the same, with their lines, the half
    /// written one and whom they are for. Once they are in Compose they are kept there only.
    @Test func commentsOutliveTheAppUntilTheyAreInCompose() async throws {
        defer { clean() }
        let first = await relaunched()
        let place = try write(first.slots.slot(for: key).review)
        await first.flush()
        let second = await relaunched(), review = second.slots.slot(for: key).review
        #expect(review.comments(place) == first.slots.slot(for: key).review.comments(place) && review.comments(place).count == 1)
        #expect(review.unfinished(place, file: "b")?.entry.comment.text == "Half")
        #expect(review.comments(place).first?.agent == Self.agent && review.unfinished(place, file: "b")?.entry.agent == Self.agent)
        // Its lines are found again in the file as it is now.
        review.refresh(place, file: "a", diff: FileDiff(ChangesModelTests.diff("a", ["+new", " a", "+b", " c"], stamp: "2")))
        #expect(review.comments(place).first?.comment.state == .current && review.comments(place).first?.comment.lines.first?.new == 3)
        #expect(second.add(DraftItem(pieces: [.text("Why?")]), for: Self.agent, to: key) == .added)
        review.remove(Set(review.comments(place).map(\.id)))
        review.write(nil, place, file: "b", agent: nil)
        await second.flush()
        let third = await relaunched().slots.slot(for: key)
        #expect(third.draft.recipient == Self.agent && third.review.comments(place).isEmpty && third.review.saved == nil)
        #expect(try !onDisk().contains("review"))
    }

    /// The drafts' rules: their life, their session, and nothing of the sample computer.
    @Test func commentsGoAsDraftsDo() async throws {
        defer { clean() }
        let first = await relaunched()
        _ = try write(first.slots.slot(for: key).review)
        _ = try write(first.slots.slot(for: .init(server: SampleComputer.id, session: "s", block: "b")).review)
        await first.flush()
        #expect(try onDisk().components(separatedBy: "\"review\"").count == 2, "one pane's")
        let store = DraftStore(folder: folder)
        #expect(await store.load(now: Date() + DraftStore.life - 60)?.drafts.entries.count == 1)
        #expect(await store.load(now: Date() + DraftStore.life + 60)?.drafts.entries.isEmpty == true)
        first.slots.keep(servers: [key.server]) { _ in ComposeSlots.Place(sessions: ["other"], whole: true, session: { _ in nil }) }
        await first.flush()
        #expect(try !onDisk().contains("review"))
    }

    /// Written before the disk was read, for another agent: both stay, each for its own.
    @Test func commentsWrittenBeforeTheReadKeepBoth() async throws {
        defer { clean() }
        let first = await relaunched()
        let place = try write(first.slots.slot(for: key).review)
        await first.flush()
        let second = intake(), review = second.slots.slot(for: key).review
        _ = try write(review, agent: FrontProgram(pid: 8, name: "codex"))
        second.load()
        await second.flush()
        #expect(review.comments(place).map(\.comment.text).sorted() == ["Half", "Why?", "Why?"])
        #expect(review.unfinished(place, file: "b")?.entry.agent?.pid == 8)
        #expect(review.comments(place).compactMap(\.agent?.pid).sorted() == [7, 7, 8])
    }

    /// An item handed over during a launch, before the drafts were read, waits for them: it goes
    /// behind what was saved, and one already taken is not added again.
    @Test func anItemHandedOverBeforeTheReadWaitsForIt() async {
        defer { clean() }
        let first = await relaunched(), item = DraftItem(pieces: [.quote("a")])
        first.add(item, to: key, show: .quietly)
        await first.flush()
        let second = intake()
        second.add(item, to: key, show: .quietly)
        second.add(DraftItem(pieces: [.quote("b")]), to: key, show: .open)
        #expect(second.slots.count == 0, "nothing yet")
        second.load()
        await second.flush()
        let slot = second.slots.slot(for: key)
        #expect(slot.text == "> a\n\n> b\n\n" && slot.unsent.isEmpty && slot.open)
    }

    /// What was typed before the drafts were read stays, and so does what was read.
    @Test func aDraftTypedBeforeTheReadKeepsBoth() async {
        defer { clean() }
        let first = await relaunched()
        first.slots.slot(for: key).text = "saved"
        await first.flush()
        let second = intake()
        second.slots.slot(for: key).text = "typed"
        second.load()
        await second.flush()
        #expect(second.slots.slot(for: key).text == "typed")
        #expect(second.slots.slot(for: key).unsent.map(\.text) == ["saved"])
        let third = await relaunched()
        #expect(third.slots.slot(for: key).text == "typed" && third.slots.slot(for: key).unsent.map(\.text) == ["saved"])
    }

    /// The app ends as a message goes, right after the last letter was typed: the next launch has it,
    /// with its files, and says that it may be in the pane. Known to have arrived, it is gone.
    @Test func aMessageIsOnDiskBeforeItGoes() async throws {
        defer { clean() }
        for alone in [false, true] {
            let app = await relaunched(), slot = app.slots.slot(for: key)
            #expect(app.add(DraftItem(pieces: [.text("mess"), .file(try file("a.txt"))]), to: key, show: .quietly))
            slot.text = "message"
            let message = alone ? try #require(slot.startSend(file: slot.draft.files[0].id)) : slot.startSend()
            #expect(await slot.secure())
            let next = await relaunched().slots.slot(for: key)
            let back = alone ? try #require(next.unsent.first) : next.draft
            #expect(back.maybeTyped == true && back.text == (alone ? "" : "message"))
            #expect(try String(contentsOf: next.url(of: try #require(back.files.first)), encoding: .utf8) == "x")
            #expect(next.unsent.count == (alone ? 1 : 0))
            if alone { #expect(next.text == "message" && next.draft.maybeTyped == nil, "only the file went") }
            _ = slot.sendEnded(message, .delivered)
            slot.text = ""
            await app.flush()
            #expect(await relaunched().slots.count == 0 && copies().isEmpty)
        }
    }

    /// What is on disk once a message's fate is known. One of which nothing arrived is a draft like
    /// any other.
    @Test func theFateOfAMessageIsOnDisk() async throws {
        defer { clean() }
        for (end, text, marked) in [(TerminalStream.Delivery.delivered, "", nil), (.unknown, "message", true), (.partial, "message", true),
                                    (.refused, "message", nil), (.unsent, "message", nil)] as [(TerminalStream.Delivery, String, Bool?)] {
            let app = await relaunched(), slot = app.slots.slot(for: key)
            slot.text = "message"
            #expect(slot.sendEnded(slot.startSend(), end) == (end == .refused || end == .unsent))
            await app.flush()
            let next = await relaunched(), read = next.slots.slot(for: key)
            #expect(read.text == text && read.draft.maybeTyped == marked && read.unsent.isEmpty, "\(end)")
            read.text = ""
            await next.flush()
        }
    }

    /// The write that a send waits for has to be one with the message in it, whatever another that
    /// was under way says.
    @Test func aMessageThatIsNotOnDiskIsNotSaidToBe() async throws {
        defer { clean() }
        let store = DraftStore(folder: folder)
        let app = ComposeIntake(store: store, retries: [], say: { _ in })
        app.load()
        await app.flush()
        let slot = app.slots.slot(for: key)
        // The store is busy, so the other write has the drafts as they were, and is not done.
        let gate = Gate()
        let held = Task { await store.hold(gate) }
        #expect(await eventually { gate.reached })
        var taken = false
        app.draftsChanged = { taken = true }
        slot.text = "message"
        let other = Task { await app.flush() }
        #expect(await eventually { taken })
        let folder = folder
        // It succeeds, and then the disk is full.
        var queued = false
        let full = Task {
            queued = true
            await store.run {
                try? FileManager.default.removeItem(at: folder)
                try? Data().write(to: folder)
            }
        }
        #expect(await eventually { queued })
        _ = slot.startSend()
        let saving = Task { await slot.secure() }
        gate.open()
        await held.value
        await full.value
        #expect(await other.value)
        #expect(await !saving.value)
        try FileManager.default.removeItem(at: folder)
        #expect(await slot.secure())
        #expect(try onDisk().contains("message"))
    }

    /// Not read yet: the drafts are read before a message is said to be with them.
    @Test func aSendReadsTheDraftsFirst() async throws {
        defer { clean() }
        let first = await relaunched()
        first.slots.slot(for: key).text = "saved"
        await first.flush()
        let next = intake(), slot = next.slots.slot(for: key)
        slot.text = "typed"
        _ = slot.startSend()
        #expect(await slot.secure() && slot.text == "saved")
        #expect(try onDisk().contains("saved") && onDisk().contains("typed"))
    }

    /// The files an earlier version left for messages on their way, each naming a draft, a file, the
    /// file one was made from, or what was shared into a draft: that draft is there, and says that
    /// it may be in the pane. They go with the first write.
    @Test func anEarlierVersionsMarksMakeDraftsUncertain() async throws {
        defer { clean() }
        for named in 0..<5 {
            let app = await relaunched(), slot = app.slots.slot(for: key)
            app.add(DraftItem(pieces: [.text("look"), .file(try file("a.txt"))]), to: key, show: .quietly)
            let original = UUID(), shared = UUID()
            slot.change(file: slot.draft.files[0].id) { $0.original = original }
            slot.draft.joined = [shared]
            await app.flush()
            let ids = [slot.draft.id, slot.draft.files[0].id, original, shared, UUID()]
            // The first is the mark's own name; the others are in one with another name.
            let (name, text) = named == 0 ? (ids[0], "") : (UUID(), [UUID(), ids[named]].map(\.uuidString).joined(separator: "\n"))
            try Data(text.utf8).write(to: folder.appendingPathComponent("sent-\(name.uuidString)"))
            let store = DraftStore(folder: folder)
            let once = try #require(await store.load()), twice = try #require(await store.load())
            #expect(once.drafts == twice.drafts && once.stale)
            let next = await relaunched(), read = next.slots.slot(for: key)
            #expect(read.text == "look" && read.draft.files.count == 1)
            #expect(read.draft.maybeTyped == (named < 4 ? true : nil), "\(named)")
            #expect(try files().filter { $0.hasPrefix("sent-") }.isEmpty)
            #expect(await relaunched().slots.slot(for: key).draft == read.draft)
            read.draft = ComposeDraft()
            await next.flush()
        }
    }

    /// A full disk: the person hears of it once, and the drafts are written as soon as they can be.
    @Test func aFailedWriteIsSaidOnceAndTriedAgain() async throws {
        defer { clean() }
        var said: [String] = []
        let app = ComposeIntake(store: DraftStore(folder: folder), retries: [.milliseconds(50), .milliseconds(50), .seconds(60)],
                                say: { said.append($0) })
        app.load()
        await app.flush()
        // A file where the folder goes: no write can succeed.
        try Data().write(to: folder)
        app.slots.slot(for: key).text = "kept"
        await app.flush()
        await app.flush()
        #expect(said == [Messages.draftsNotSaved])
        // By itself, with no other change and no flush.
        try FileManager.default.removeItem(at: folder)
        await eventually { FileManager.default.fileExists(atPath: folder.appendingPathComponent("drafts.json").path) }
        #expect(try onDisk().contains("kept"))
        #expect(said.count == 1)
    }

    /// The retries are used up: the return to the app tries again.
    @Test func aReturnToTheAppWritesWhatFailed() async throws {
        defer { clean() }
        let app = ComposeIntake(store: DraftStore(folder: folder), retries: [], say: { _ in })
        app.load()
        await app.flush()
        try Data().write(to: folder)
        app.slots.slot(for: key).text = "kept"
        await app.flush()
        try FileManager.default.removeItem(at: folder)
        app.load()
        await eventually { FileManager.default.fileExists(atPath: folder.appendingPathComponent("drafts.json").path) }
        #expect(try onDisk().contains("kept"))
    }

    @Test func emptyListBeforeSyncKeepsDrafts() {
        let slots = ComposeSlots()
        slots.slot(for: key).text = "draft"
        // Not connected or not read yet, then an empty list: neither says the session is gone.
        slots.keep(servers: [key.server]) { _ in nil }
        slots.keep(servers: [key.server]) { _ in .init(sessions: [], whole: true) { _ in nil } }
        // Its session is missing, but not every session's panes were read: the tab may have moved.
        slots.keep(servers: [key.server]) { _ in .init(sessions: ["x"], whole: false) { _ in nil } }
        #expect(slots.slot(for: key).text == "draft")
        // The tab is in another session now.
        slots.keep(servers: [key.server]) { _ in .init(sessions: ["x"], whole: true) { _ in "x" } }
        #expect(slots.count == 1)
        #expect(slots.slot(for: .init(server: key.server, session: "x", block: "b")).text == "draft")
        // Its pane closed with the session, then its computer was removed.
        slots.keep(servers: [key.server]) { _ in .init(sessions: ["y"], whole: true) { _ in nil } }
        #expect(slots.count == 0)
        slots.slot(for: key).text = "draft"
        slots.keep(servers: []) { _ in nil }
        #expect(slots.count == 0)
    }

    /// Past its life a draft goes from disk too, with nobody editing another.
    @Test func expiry() async throws {
        defer { clean() }
        let first = await relaunched()
        var old = ComposeDraft()
        old.text = "old"
        old.edited = Date().addingTimeInterval(60 - DraftStore.life)
        first.slots.slot(for: key).draft = old
        await first.flush()
        #expect(await relaunched().slots.slot(for: key).text == "old", "not yet")
        old.edited = Date().addingTimeInterval(-60 - DraftStore.life)
        first.slots.slot(for: key).draft = old
        // A file set aside holds drafts too.
        let aside = folder.appendingPathComponent("aside-x.json")
        try Data("old".utf8).write(to: aside)
        try FileManager.default.setAttributes([.modificationDate: old.edited], ofItemAtPath: aside.path)
        await first.flush()
        #expect(try onDisk().contains("old"))
        #expect(await relaunched().slots.count == 0)
        #expect(try !onDisk().contains("old"))
        #expect(try files() == ["drafts.json"])
    }

    /// A newer app's file, or a damaged one, is kept beside and never written over.
    @Test func newerVersion() async throws {
        defer { clean() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for text in [#"{"version":99,"later":true}"#, "{ damaged"] {
            try Data(text.utf8).write(to: folder.appendingPathComponent("drafts.json"))
            let app = await relaunched()
            #expect(app.slots.count == 0)
            app.slots.slot(for: key).text = "new"
            await app.flush()
            let kept = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("aside-") }
                .map { try String(contentsOf: $0, encoding: .utf8) }
            #expect(kept.contains(text))
        }
    }

    /// Before the phone's first unlock the file is there and can't be read: nothing is written
    /// over it, and a later try reads it.
    @Test func aFileThatCantBeReadYetIsLeftAlone() async throws {
        defer { clean() }
        let first = await relaunched()
        first.slots.slot(for: key).text = "saved"
        await first.flush()
        let file = folder.appendingPathComponent("drafts.json"), files = FileManager.default
        try files.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        let second = await relaunched()
        #expect(second.slots.count == 0)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        second.load()
        await second.flush()
        #expect(second.slots.slot(for: key).text == "saved")
    }

    // MARK: Files

    private func file(_ name: String, _ text: String = "x") throws -> StagedFile {
        try FileStaging.stage(data: Data(text.utf8), as: name)
    }

    private func copies() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("files").path)) ?? []).sorted()
    }

    /// The copy lives as long as a draft, or a message on its way, needs it.
    @Test func aFileOutlivesTheAppAndGoesWithItsMessage() async throws {
        defer { clean() }
        let first = await relaunched(), shot = try file("a b.txt")
        #expect(first.add(DraftItem(pieces: [.text("look"), .file(shot)]), to: key, show: .quietly))
        #expect(!FileManager.default.fileExists(atPath: shot.url.path), "taken over")
        await first.flush()
        let second = await relaunched(), slot = second.slots.slot(for: key)
        #expect(slot.draft.files.map(\.name) == ["a b.txt"])
        #expect(try String(contentsOf: slot.url(of: slot.draft.files[0]), encoding: .utf8) == "x")
        let message = slot.startSend()
        await second.flush()
        #expect(copies().count == 1, "on its way: it may come back")
        #expect(slot.sendEnded(message, .refused) && slot.draft.files.count == 1)
        await second.flush()
        #expect(copies().count == 1)
        _ = slot.sendEnded(slot.startSend(), .delivered)
        await second.flush()
        #expect(copies().isEmpty)
    }

    /// A file that went by itself and never arrived is one of the draft's again, beside what the
    /// person wrote meanwhile. One whose fate isn't known is a draft of its own, and stays one after
    /// another try: only that one may be in the pane.
    @Test func aFileSentAloneJoinsItsDraftOnlyWhenNothingArrived() async throws {
        defer { clean() }
        let app = await relaunched(), slot = app.slots.slot(for: key)
        for (end, joins) in [(TerminalStream.Delivery.refused, true), (.unsent, true), (.unknown, false)] {
            app.add(DraftItem(pieces: [.file(try file("a.txt"))]), to: key, show: .quietly)
            let message = try #require(slot.startSend(file: slot.draft.files[0].id))
            #expect(slot.startSend(file: message.files[0].id) == nil, "once")
            slot.text = "typed"
            #expect(slot.sendEnded(message, end, joins: true) == joins)
            #expect(slot.draft.files.count == (joins ? 1 : 0) && slot.text == "typed" && slot.draft.maybeTyped == nil)
            #expect(slot.unsent.map(\.files.count) == (joins ? [] : [1]))
            slot.draft = ComposeDraft()
        }
        slot.takeUnsent()
        #expect(slot.draft.maybeTyped == true)
        let again = try #require(slot.startSend(file: slot.draft.files[0].id))
        slot.text = "typed"
        #expect(!slot.sendEnded(again, .unsent, joins: true))
        #expect(slot.draft.files.isEmpty && slot.unsent.map(\.maybeTyped) == [true])
        slot.draft = ComposeDraft()
        slot.takeUnsent()
        slot.remove(file: slot.draft.files[0].id)
        #expect(slot.draft.maybeTyped == nil)
        await app.flush()
        #expect(copies().isEmpty)
    }

    /// A copy that was replaced (`ImagePrep`) or removed before any write named it goes too.
    @Test func aCopyNoWriteEverNamedGoes() async throws {
        defer { clean() }
        let app = await relaunched(), slot = app.slots.slot(for: key)
        app.add(DraftItem(pieces: [.file(try file("a.txt")), .file(try file("b.txt"))]), to: key, show: .quietly)
        let better = try #require(DraftFile(FileStaging.stage(data: Data("y".utf8), as: "a.jpg", in: slot.folder)))
        #expect(slot.change(file: slot.draft.files[0].id) { $0 = better })
        slot.remove(file: slot.draft.files[1].id)
        #expect(copies().count == 3)
        await app.flush()
        #expect(copies() == [better.id.uuidString])
    }

    /// A write that fails keeps the copies the drafts on disk still name.
    @Test func aFailedWriteKeepsTheCopies() async throws {
        defer { clean() }
        let app = ComposeIntake(store: DraftStore(folder: folder), retries: [], say: { _ in })
        app.load()
        await app.flush()
        app.add(DraftItem(pieces: [.file(try file("a.txt"))]), to: key, show: .quietly)
        await app.flush()
        // A folder in the file's place: no write can succeed.
        let list = folder.appendingPathComponent("drafts.json")
        try FileManager.default.removeItem(at: list)
        try FileManager.default.createDirectory(at: list.appendingPathComponent("x"), withIntermediateDirectories: true)
        app.slots.slot(for: key).draft = ComposeDraft()
        await app.flush()
        #expect(copies().count == 1)
        try FileManager.default.removeItem(at: list)
        await app.flush()
        #expect(copies().isEmpty)
    }

    /// What a killed run left goes at the next launch; what a list set aside may name stays.
    @Test func filesNoDraftNamesGoAtLaunch() async throws {
        defer { clean() }
        let first = await relaunched()
        first.add(DraftItem(pieces: [.file(try file("kept"))]), to: key, show: .quietly)
        await first.flush()
        let kept = copies()
        _ = try FileStaging.stage(data: Data(), as: "left", in: folder.appendingPathComponent("files"))
        try await Task.sleep(for: .milliseconds(20))
        _ = await relaunched()
        #expect(copies() == kept)
        try Data("{ damaged".utf8).write(to: folder.appendingPathComponent("drafts.json"))
        _ = await relaunched()
        #expect(copies() == kept)
    }

    /// Over a limit nothing is added, and the files are still the caller's.
    @Test func tooManyFilesAddNothing() async throws {
        defer { clean() }
        let app = await relaunched(), slot = app.slots.slot(for: key)
        let ten = try (0..<10).map { DraftPiece.file(try file("\($0)")) }
        #expect(app.add(DraftItem(pieces: ten), to: key, show: .quietly))
        let more = try file("more")
        #expect(!app.add(DraftItem(pieces: [.text("t"), .file(more)]), to: key, show: .quietly))
        #expect(slot.draft.files.count == 10 && slot.text.isEmpty)
        #expect(FileManager.default.fileExists(atPath: more.url.path))
        let big = StagedFile(url: more.url, name: "big", size: ComposeDraft.bytesLimit)
        let other = TerminalHostPool.Key(server: key.server, session: "s", block: "c")
        #expect(!app.add(DraftItem(pieces: [.file(big)]), to: other, show: .quietly))
        FileStaging.discard([more])
    }

    @Test func theSampleComputersDraftsAreNotSaved() async throws {
        defer { clean() }
        let app = await relaunched()
        let sample = TerminalHostPool.Key(server: SampleComputer.id, session: "s", block: "b")
        let slot = app.slots.slot(for: sample)
        slot.text = "try"
        _ = slot.sendEnded(slot.startSend(), .delivered)
        slot.text = "again"
        // Its copies are never in the drafts' folder, and go as soon as nothing needs them.
        #expect(app.add(DraftItem(pieces: [.file(try file("a.txt")), .file(try file("b.txt"))]), to: sample, show: .quietly))
        let urls = slot.draft.files.map(slot.url)
        #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        slot.remove(file: slot.draft.files[0].id)
        #expect(!FileManager.default.fileExists(atPath: urls[0].path) && FileManager.default.fileExists(atPath: urls[1].path))
        let message = slot.startSend()
        #expect(slot.sendEnded(message, .unsent) && FileManager.default.fileExists(atPath: urls[1].path))
        _ = slot.sendEnded(slot.startSend(), .delivered)
        #expect(!FileManager.default.fileExists(atPath: urls[1].path))
        slot.text = "last"
        await app.flush()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(await relaunched().slots.count == 0)
        // Nor does a later write of another computer's draft say that it was used.
        let item = DraftItem(pieces: [.text("t")])
        #expect(app.add(item, to: sample, show: .quietly) && app.add(item, to: sample, show: .quietly))
        #expect(slot.text == "last\n\nt", "once")
        app.slots.slot(for: key).text = "mine"
        await app.flush()
        #expect(try !onDisk().contains(item.id.uuidString))
    }
}

/// Holds a `DraftStore` until the test lets it go on.
private final class Gate: @unchecked Sendable {
    // Safe: `entered` is only touched under `lock`, and the semaphore is thread safe.
    private let lock = NSLock(), semaphore = DispatchSemaphore(value: 0)
    private var entered = false
    var reached: Bool { lock.withLock { entered } }
    func wait() {
        lock.withLock { entered = true }
        semaphore.wait()
    }
    func open() { semaphore.signal() }
}

private extension DraftStore {
    func hold(_ gate: Gate) { gate.wait() }
    func run(_ body: @Sendable () -> Void) { body() }
}
