import Foundation
import Testing
@testable import GlanceModel

/// Every test has its own temporary directory: none touches an App Group container.
@Suite final class ShareBoxTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("share-box-\(UUID().uuidString)", isDirectory: true)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let target = ShareTargets.Row(server: "a", serverName: "a", session: "s", window: "w", block: "b", kind: nil, symbol: "cpu",
                                          name: "Program", place: "", seen: Date(timeIntervalSince1970: 0))
    private var box: ShareBox { ShareBox(directory: root) }

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }

    private func source(_ name: String, bytes: Int = 4) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    /// A file with nothing on disk behind most of it.
    private func hollow(_ name: String, bytes: Int64) throws -> URL {
        let url = try source(name, bytes: 0), handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
        return url
    }

    private func put(_ files: [URL], at date: Date? = nil) throws -> SharedItem {
        let id = UUID(), folder = try box.begin(id, now: date ?? now)
        var item = SharedItem(id: id, made: date ?? now, target: target)
        for (i, f) in files.enumerated() {
            item.files.append(try box.copy(f, as: f.lastPathComponent, index: i, into: folder, before: item.bytes))
        }
        try box.commit(item, in: folder)
        return item
    }

    private func left(_ folder: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("share/\(folder)").path)) ?? []
    }

    @Test func anItemArrivesWholeWithItsFilesAndGoesWhole() throws {
        let shot = try source("shot.png"), folder = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let twin = folder.appendingPathComponent("shot.png")
        try Data([1, 2]).write(to: twin)
        let item = try put([shot, twin])
        #expect(box.items() == [item])
        #expect(try box.files(of: item).map { try Data(contentsOf: $0).count } == [4, 2])
        #expect(left("tmp").isEmpty)
        box.remove(item.id)
        #expect(box.items().isEmpty && left("inbox").isEmpty && left("tmp").isEmpty)
        #expect(box.files(of: item).isEmpty)
        box.remove(item.id)
    }

    /// The extension was ended while it copied: the app never sees the item, and it goes.
    @Test func halfAnItemIsNeverOfferedAndGoesAfterAnHour() throws {
        let folder = try box.begin(UUID(), now: now)
        _ = try box.copy(try source("a.txt"), as: "a.txt", index: 0, into: folder, before: 0)
        #expect(box.items().isEmpty)
        box.sweep(now: now.addingTimeInterval(1800))
        #expect(left("tmp").count == 1)
        box.sweep(now: now.addingTimeInterval(3700))
        #expect(left("tmp").isEmpty)
        #expect(!box.takeExpired(), "nothing that was shared is lost")
    }

    @Test func anItemGoesAfterAWeekAndThatIsSaidOnce() throws {
        let old = try put([]), new = try put([], at: now.addingTimeInterval(3 * 86400))
        // One that this version can't read goes as well.
        let strange = root.appendingPathComponent("share/inbox/\(Int(now.timeIntervalSince1970))-x", isDirectory: true)
        try FileManager.default.createDirectory(at: strange, withIntermediateDirectories: true)
        box.sweep(now: now.addingTimeInterval(6 * 86400))
        #expect(box.items() == [old, new] && !box.takeExpired())
        box.sweep(now: now.addingTimeInterval(8 * 86400))
        #expect(box.items() == [new] && left("inbox").count == 1)
        #expect(box.takeExpired())
        #expect(!box.takeExpired())
    }

    @Test func whatIsTooBigOrNoFileIsTurnedDownBeforeItIsCopied() throws {
        let folder = try box.begin(UUID(), now: now)
        func copy(_ url: URL, index: Int = 0, before: Int64 = 0) throws { _ = try box.copy(url, as: "f", index: index, into: folder, before: before) }
        let big = try hollow("big.mov", bytes: ShareBox.fileBytes + 1), small = try source("a.txt")
        #expect(throws: ShareProblem.tooBig) { try copy(big) }
        #expect(throws: ShareProblem.tooBig) { try copy(small, before: ShareBox.inboxBytes) }
        #expect(throws: ShareProblem.tooMany) { try copy(small, index: ShareBox.fileLimit) }
        #expect(throws: ShareProblem.unreadable) { try copy(root) }
        #expect(throws: ShareProblem.unreadable) { try copy(root.appendingPathComponent("gone")) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        // Cancelled meanwhile: its folder isn't made again.
        try FileManager.default.removeItem(at: folder)
        #expect(throws: ShareProblem.noRoom) { try copy(small) }
        #expect(left("tmp").isEmpty)
    }

    @Test func aFullInboxTurnsANewItemDownAndKeepsTheOldOnes() throws {
        let half = try hollow("half.mov", bytes: 90_000_000)
        let first = try put([half]), second = try put([half])
        #expect(throws: ShareProblem.full) { try self.put([half]) }
        #expect(Set(box.items().map(\.id)) == [first.id, second.id])
    }

    /// Whatever name an app gives, the file stays in its item's folder.
    @Test func aNameNeverLeavesItsFolder() throws {
        for (given, kept) in [("../../targets.json", "targets.json"), ("..", "File"), ("", "File"), ("a/b.txt", "b.txt"), (".env", ".env")] {
            #expect(ShareBox.clean(given) == kept)
        }
        let long = ShareBox.clean(String(repeating: "é", count: 300) + ".png")
        #expect(long.utf8.count <= 200 && long.hasSuffix("é.png"))
        let id = UUID(), folder = try box.begin(id, now: now)
        let file = SharedItem.File(name: "../../../targets.json", size: 1)
        let item = SharedItem(id: id, made: now, target: target, files: [file])
        try box.commit(item, in: folder)
        #expect(box.files(of: item).allSatisfy { $0.path.contains("/inbox/") && !$0.path.contains("..") })
    }

    /// The app and the extension at once (iPad, the open Duo): every item read is a whole one.
    @Test func itemsPutWhileTheAppReadsAreWhole() async throws {
        let box = box, target = target, now = now, file = try source("a.txt")
        await withTaskGroup(of: Void.self) { g in
            for _ in 0..<20 {
                g.addTask {
                    let id = UUID()
                    guard let folder = try? box.begin(id, now: now),
                          let copy = try? box.copy(file, as: "a.txt", index: 0, into: folder, before: 0) else { return }
                    try? box.commit(SharedItem(id: id, made: now, target: target, files: [copy]), in: folder)
                }
                g.addTask {
                    for item in box.items() { #expect(box.files(of: item).allSatisfy { FileManager.default.fileExists(atPath: $0.path) }) }
                }
            }
        }
        #expect(box.items().count == 20)
    }

    @Test func aListOfANewerAppIsNone() throws {
        var list = ShareTargets(machines: [], recent: [], previous: nil, now: now)
        try box.write(list)
        #expect(box.targets() == list)
        list.v = 2
        try box.write(list)
        #expect(box.targets() == nil)
    }
}
