import Foundation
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
        #expect(second.slots.slot(for: key).unsent.text == "saved")
        let third = await relaunched()
        #expect(third.slots.slot(for: key).text == "typed" && third.slots.slot(for: key).unsent.text == "saved")
    }

    /// Sent: gone from disk once it left, and there again if the app ended before that was known.
    @Test func sentDraftIsGone() async {
        defer { clean() }
        let first = await relaunched(), slot = first.slots.slot(for: key)
        slot.text = "message"
        let message = slot.startSend()
        #expect(slot.text.isEmpty)
        await first.flush()
        #expect(await relaunched().slots.slot(for: key).text == "message")
        #expect(!slot.sendEnded(message, .delivered))
        await first.flush()
        #expect(await relaunched().slots.count == 0)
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

    @Test func expiry() async {
        defer { clean() }
        let first = await relaunched()
        first.slots.slot(for: key).text = "old"
        await first.flush()
        let nearly = Date().addingTimeInterval(DraftStore.life - 60), past = Date().addingTimeInterval(DraftStore.life + 60)
        #expect(await DraftStore(folder: folder).load(now: nearly)?.entries.count == 1)
        #expect(await DraftStore(folder: folder).load(now: past)?.entries.isEmpty == true)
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

    private func onDisk() -> [String] {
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
        #expect(onDisk().count == 1, "on its way: it may come back")
        #expect(slot.sendEnded(message, .unsent) && slot.draft.files.count == 1)
        _ = slot.sendEnded(slot.startSend(), .delivered)
        await second.flush()
        #expect(onDisk().isEmpty)
    }

    /// What a killed run left goes at the next launch; what a list set aside may name stays.
    @Test func filesNoDraftNamesGoAtLaunch() async throws {
        defer { clean() }
        let first = await relaunched()
        first.add(DraftItem(pieces: [.file(try file("kept"))]), to: key, show: .quietly)
        await first.flush()
        let kept = onDisk()
        _ = try FileStaging.stage(data: Data(), as: "left", in: folder.appendingPathComponent("files"))
        try await Task.sleep(for: .milliseconds(20))
        _ = await relaunched()
        #expect(onDisk() == kept)
        try Data("{ damaged".utf8).write(to: folder.appendingPathComponent("drafts.json"))
        _ = await relaunched()
        #expect(onDisk() == kept)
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

    @Test func theSampleComputersDraftsAreNotSaved() async {
        defer { clean() }
        let app = await relaunched()
        app.slots.slot(for: .init(server: SampleComputer.id, session: "s", block: "b")).text = "try"
        await app.flush()
        #expect(await relaunched().slots.count == 0)
    }
}
