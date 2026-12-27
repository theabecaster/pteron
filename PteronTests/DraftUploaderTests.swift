import Foundation
import Testing
@testable import Pteron
import RexKit

/// A draft's files on their way to the computer: when they go, what waits for a tap, and that
/// nothing else happens.
@MainActor
final class DraftUploaderTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("uploads-\(UUID().uuidString)")
    private let slot = ComposeSlot()
    private let up = DraftUploader()
    private var uploads: [String] = []
    private var clock = Date()
    private var route: DraftUploader.Route? = .upload
    /// Uploads wait here until the test answers them, while this is on.
    private var holds = false
    private var waiting: [(DraftUploader.Job, CheckedContinuation<Void, Error>)] = []

    init() {
        slot.folder = folder
        slot.open = true
        up.slot = { [unowned self] in slot }
        up.route = { [unowned self] in route }
        up.now = { [unowned self] in clock }
        up.expensive = { false }
        up.prepare = { file, _ in .ready(file) }
        up.upload = { [unowned self] _, name, job, progress in
            uploads.append(name)
            progress(0.4)
            if holds { try await withCheckedThrowingContinuation { waiting.append((job, $0)) } }
            return "/tmp/x/" + name
        }
        slot.shown = { [unowned self] in up.poke() }
        up.onChange = { [unowned self] in up.poke() }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func add(_ name: String, size: Int64? = nil) throws {
        var f = try #require(DraftFile(FileStaging.stage(data: Data("x".utf8), as: name, in: folder)))
        if let size {
            f.size = size
            f.prepared = true
        }
        slot.draft.files.append(f)
    }

    private func eventually(_ done: () -> Bool) async -> Bool {
        for _ in 0..<1000 {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return done()
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(60)) }

    private var title: String? { up.capsule(for: slot.draft.files)?.title }
    private var ready: Bool { up.capsule(for: slot.draft.files)?.ready == true }

    @Test func filesGoOneAtATimeWhileComposeIsOpenAndOnline() async throws {
        slot.open = false
        try add("a.txt")
        try add("b.txt")
        await settle()
        #expect(uploads.isEmpty, "compose is closed")
        slot.open = true
        route = nil
        up.poke()
        await settle()
        #expect(uploads.isEmpty && title == "2 files · Waiting", "offline")
        route = .upload
        holds = true
        up.poke()
        #expect(await eventually { waiting.count == 1 })
        #expect(uploads == ["a.txt"] && title == "2 files · 20%" && !ready)
        holds = false
        waiting.removeFirst().1.resume()
        #expect(await eventually { ready })
        #expect(uploads == ["a.txt", "b.txt"] && title == "2 files")
        #expect(slot.draft.files.map(\.remotePath) == ["/tmp/x/a.txt", "/tmp/x/b.txt"])
        #expect(slot.draft.files.allSatisfy { FileManager.default.fileExists(atPath: slot.url(of: $0).path) }, "kept until it left")
    }

    @Test func oldPathUploadsAgain() async throws {
        try add("a.txt")
        #expect(await eventually { ready })
        clock += DraftFile.uploadLife - 60
        up.poke()
        await settle()
        #expect(uploads.count == 1 && ready)
        clock += 120
        #expect(!ready && !up.isReady(slot.draft.files))
        up.poke()
        #expect(await eventually { ready })
        #expect(uploads.count == 2)
    }

    /// Whatever became of the work on a file, nothing of it is left beside the draft's own copies.
    @Test func preparingLeavesNothingBehind() async throws {
        up.prepare = { file, root in
            let made = try? FileStaging.stage(data: Data("yy".utf8), as: "a.jpg", in: root)
            return made.map { .ready($0) } ?? .locationKept(file)
        }
        try add("a.heic")
        let first = slot.draft.files[0].id
        #expect(await eventually { ready })
        let new = slot.draft.files[0]
        #expect(new.name == "a.jpg" && new.size == 2 && FileManager.default.fileExists(atPath: slot.url(of: new).path))
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == [first.uuidString, new.id.uuidString])
        // Taken out of the draft while it is worked on.
        try add("b.heic")
        let second = slot.draft.files[1].id
        slot.remove(file: second)
        await settle()
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path))
            == [first.uuidString, new.id.uuidString, second.uuidString])
    }

    @Test func anImageThatKeptItsLocationWaitsForAYes() async throws {
        up.prepare = { file, _ in .locationKept(file) }
        try add("a.jpg")
        #expect(await eventually { title == "Send with Location…" })
        await settle()
        #expect(uploads.isEmpty)
        let id = slot.draft.files[0].id
        #expect(up.capsule(for: slot.draft.files)?.tap == .location(id))
        slot.change(file: id) { $0.locationKept = false }
        #expect(await eventually { ready })
        #expect(uploads == ["a.jpg"])
    }

    @Test func aLargeUploadOnCellularWaitsForATap() async throws {
        up.expensive = { true }
        try add("a.mov", size: SendTarget.expensiveLimit + 1)
        #expect(await eventually { up.capsule(for: slot.draft.files)?.tap == .cellular })
        await settle()
        #expect(uploads.isEmpty)
        up.allowCellular()
        #expect(await eventually { ready })
    }

    @Test func aFailedUploadWaitsForTryAgain() async throws {
        holds = true
        try add("a.txt")
        #expect(await eventually { waiting.count == 1 })
        waiting.removeFirst().1.resume(throwing: RexError.local("lost"))
        #expect(await eventually { title == "Try Again" })
        await settle()
        #expect(uploads.count == 1 && !ready)
        holds = false
        up.tryAgain()
        #expect(await eventually { ready })
    }

    /// Lost with the connection: it goes by itself once the computer is back.
    @Test func anUploadCutOffByTheConnectionGoesAgain() async throws {
        holds = true
        try add("a.txt")
        #expect(await eventually { waiting.count == 1 })
        route = nil
        waiting.removeFirst().1.resume(throwing: RexError.local("lost"))
        await settle()
        #expect(title == "a.txt · Waiting")
        holds = false
        route = .upload
        up.poke()
        #expect(await eventually { ready })
    }

    @Test func aRemovedFileStopsItsUpload() async throws {
        holds = true
        try add("a.txt")
        #expect(await eventually { waiting.count == 1 })
        let (job, end) = waiting.removeFirst()
        slot.remove(file: slot.draft.files[0].id)
        #expect(job.cancelled)
        end.resume()
        await settle()
        #expect(slot.draft.isEmpty && title == nil)
    }

    /// Where the computer types the path itself, nothing goes without a tap.
    @Test func withoutAnUploadThatTypesNothingItOnlyOffersInsert() async throws {
        route = .insert
        try add("a.txt")
        #expect(await eventually { title == "Insert a.txt" })
        await settle()
        #expect(uploads.isEmpty && !ready)
    }
}
