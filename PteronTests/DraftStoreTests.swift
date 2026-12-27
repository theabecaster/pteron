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

    /// A launch after the app ended at any moment of a send. Waiting to leave, the message is a
    /// draft again. From its first byte on it may have been sent: it is never offered again, also
    /// when nothing was written since, and a launch says once that nobody knows.
    @Test func sentDraftIsGone() async throws {
        defer { clean() }
        var said: [String] = []
        func launch() async -> ComposeIntake {
            let app = ComposeIntake(store: DraftStore(folder: folder), say: { said.append($0) })
            app.load()
            await app.flush()
            return app
        }
        let first = await launch(), slot = first.slots.slot(for: key)
        slot.text = "message"
        let message = slot.startSend()
        #expect(slot.text.isEmpty)
        await first.flush()
        #expect(await launch().slots.slot(for: key).text == "message")
        #expect(said.isEmpty)
        // No write after this one: the drafts on disk still hold it.
        slot.sendLeaves(message)
        #expect(try onDisk().contains("message"))
        let second = await launch()
        #expect(second.slots.count == 0)
        #expect(said == [Messages.sentUnknown])
        #expect(try !onDisk().contains("message"))
        #expect(await launch().slots.count == 0)
        #expect(said.count == 1, "said once")
    }

    /// Once it is known what became of a message nothing of it is left on disk, and one of which
    /// nothing arrived is a draft like any other.
    @Test func theMarkOfASentMessageGoesWithItsFate() async throws {
        defer { clean() }
        for (end, text) in [(TerminalStream.Delivery.delivered, ""), (.unknown, ""), (.partial, ""), (.refused, "message")] {
            var said: [String] = []
            let app = await relaunched(), slot = app.slots.slot(for: key)
            slot.text = "message"
            await app.flush()
            let message = slot.startSend()
            slot.sendLeaves(message)
            #expect(slot.sendEnded(message, end) == !text.isEmpty)
            await app.flush()
            #expect(try files() == ["drafts.json"], "\(end)")
            let next = ComposeIntake(store: DraftStore(folder: folder), say: { said.append($0) })
            next.load()
            await next.flush()
            #expect(next.slots.slot(for: key).text == text && said.isEmpty, "\(end)")
            next.slots.slot(for: key).text = ""
            await next.flush()
        }
    }

    /// The mark can't be made: the drafts on disk go, so none of them is what was sent.
    @Test func aMessageThatCantBeMarkedTakesTheFileAlong() async throws {
        defer { clean() }
        let app = await relaunched(), slot = app.slots.slot(for: key)
        slot.text = "message"
        await app.flush()
        let message = slot.startSend()
        // A folder in the mark's place.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sent-\(message.id.uuidString)"),
                                                withIntermediateDirectories: false)
        slot.sendLeaves(message)
        #expect(try !files().contains("drafts.json"))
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
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: folder.appendingPathComponent("drafts.json").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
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
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: folder.appendingPathComponent("drafts.json").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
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

    @Test func theSampleComputersDraftsAreNotSaved() async {
        defer { clean() }
        let app = await relaunched()
        let slot = app.slots.slot(for: .init(server: SampleComputer.id, session: "s", block: "b"))
        slot.text = "try"
        slot.sendLeaves(slot.startSend())
        slot.text = "again"
        await app.flush()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(await relaunched().slots.count == 0)
    }
}
