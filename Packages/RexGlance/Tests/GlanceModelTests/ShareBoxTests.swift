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
        #expect(!box.hasExpired, "nothing that was shared is lost")
    }

    @Test func anItemGoesAfterAWeekAndThatIsSaidOnce() throws {
        let old = try put([]), new = try put([], at: now.addingTimeInterval(3 * 86400))
        // One that this version can't read goes as well.
        let strange = root.appendingPathComponent("share/inbox/\(Int(now.timeIntervalSince1970))-x", isDirectory: true)
        try FileManager.default.createDirectory(at: strange, withIntermediateDirectories: true)
        box.sweep(now: now.addingTimeInterval(6 * 86400))
        #expect(box.items() == [old, new] && !box.hasExpired)
        box.sweep(now: now.addingTimeInterval(8 * 86400))
        #expect(box.items() == [new] && left("inbox").count == 1)
        #expect(box.hasExpired && box.hasExpired, "until the person was told")
        box.expiryTold()
        #expect(!box.hasExpired)
    }

    /// Where it can't be noted that something goes, it stays.
    @Test func nothingExpiresWithoutAWord() throws {
        let old = try put([])
        try FileManager.default.createDirectory(at: root.appendingPathComponent("share/expired/x"), withIntermediateDirectories: true)
        box.sweep(now: now.addingTimeInterval(8 * 86400))
        #expect(box.items() == [old])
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

    /// Sheets of several apps add at once, near the limit: as many get in as fit.
    @Test func sheetsThatAddAtOnceStayUnderTheLimit() async throws {
        let box = box, target = target, now = now, half = try hollow("half.mov", bytes: 90_000_000)
        let ready = try (0..<8).map { _ in
            let id = UUID(), folder = try box.begin(id, now: now)
            let file = try box.copy(half, as: "half.mov", index: 0, into: folder, before: 0)
            return (SharedItem(id: id, made: now, target: target, files: [file]), folder)
        }
        let results = await withTaskGroup(of: ShareProblem?.self) { g in
            for (item, folder) in ready {
                g.addTask {
                    do { try box.commit(item, in: folder) } catch { return error as? ShareProblem ?? .unreadable }
                    return nil
                }
            }
            return await g.reduce(into: [ShareProblem?]()) { $0.append($1) }
        }
        #expect(results.count(where: { $0 == nil }) == 2 && results.count(where: { $0 == .full }) == 6)
        #expect(box.items().count == 2)
    }

    #if os(macOS)
    /// Another process holds the lock: an item gets in only after it lets go.
    @Test func anItemWaitsForAnotherProcess() async throws {
        _ = try put([])
        let other = Process(), input = Pipe(), output = Pipe()
        other.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        other.arguments = ["-k", root.appendingPathComponent("share/lock").path, "/bin/sh", "-c", "echo held; read x"]
        other.standardInput = input
        other.standardOutput = output
        try other.run()
        #expect(output.fileHandleForReading.availableData.count > 0)
        let box = box, target = target, now = now
        let adding = Task.detached {
            let id = UUID()
            try box.commit(SharedItem(id: id, made: now, target: target), in: try box.begin(id, now: now))
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(box.items().count == 1)
        try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
        try await adding.value
        other.waitUntilExit()
        #expect(box.items().count == 2)
    }
    #endif

    @Test func textCountsAndSoDoesHowManyWait() throws {
        func add(message: String = "", text: String? = nil, link: String? = nil) throws {
            let id = UUID()
            try box.commit(SharedItem(id: id, made: now, target: target, message: message, text: text, link: link), in: try box.begin(id, now: now))
        }
        func long(_ count: Int) -> String { String(repeating: "a", count: count) }
        #expect(throws: ShareProblem.tooLong) { try add(message: long(ShareBox.messageBytes + 1)) }
        #expect(throws: ShareProblem.tooLong) { try add(text: long(ShareBox.textBytes), link: "https://a.b") }
        try add(message: long(ShareBox.messageBytes), text: long(ShareBox.textBytes))
        // Its files take all but a little of the room: a text doesn't fit any more.
        let id = UUID(), folder = try box.begin(id, now: now)
        var big = SharedItem(id: id, made: now, target: target)
        for (i, size) in [100_000_000, 99_900_000].enumerated() {
            big.files.append(try box.copy(try hollow("\(i).mov", bytes: Int64(size)), as: "\(i).mov", index: i, into: folder, before: big.bytes))
        }
        try box.commit(big, in: folder)
        #expect(throws: ShareProblem.full) { try add(text: long(60_000)) }
        box.remove(id)
        // Two of the largest files, alone in the inbox: what is written beside them doesn't count.
        for item in box.items() { box.remove(item.id) }
        let full = try hollow("full.mov", bytes: ShareBox.fileBytes), two = try put([full, full])
        #expect(box.items() == [two])
        #expect(throws: ShareProblem.full) { try add(text: "a") }
        box.remove(two.id)
        try add(text: "a")
        for _ in 1..<ShareBox.itemLimit { try add(text: "a") }
        #expect(throws: ShareProblem.full) { try add(text: "a") }
    }

    /// The folder was made and the app ended before it was left out of backups.
    @Test func theFolderIsLeftOutOfBackupsAlsoWhenItWasThere() throws {
        let share = root.appendingPathComponent("share", isDirectory: true)
        try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        _ = try box.begin(UUID(), now: now)
        #expect(try URL(fileURLWithPath: share.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func anotherAgentIsWrittenOverTheFirst() throws {
        let item = try put([try source("a.txt")])
        var other = target
        other.block = "c"
        #expect(box.retarget(item.id, to: other))
        #expect(box.items().map(\.target?.block) == ["c"] && box.items().first?.files == item.files)
        #expect(!box.retarget(UUID(), to: other))
        #expect(box.ids() == [item.id])
    }

    /// Whatever name an app gives, the file stays in its item's folder.
    @Test func aNameNeverLeavesItsFolder() throws {
        for (given, kept) in [("../../targets.json", "targets.json"), ("..", "File"), ("", "File"), ("a/b.txt", "b.txt"), (".env", ".env"),
                              ("a\u{202E}gnp.exe", "agnp.exe"), ("a\u{200F}\u{2028}\nb.txt", "ab.txt")] {
            #expect(UploadName.sanitize(given) == kept)
        }
        let long = UploadName.sanitize(String(repeating: "é", count: 300) + ".png")
        #expect(long.utf8.count <= 200 && long.hasSuffix("é.png"))
        // One character that is longer than a name may be, and a cut that ends in a space.
        #expect(UploadName.sanitize("a" + String(repeating: "\u{301}", count: 200)) == "File")
        #expect(UploadName.sanitize(String(repeating: "a", count: 199) + " b") == String(repeating: "a", count: 199))
        let folder0 = try box.begin(UUID(), now: now)
        #expect(try box.copy(try source("a.txt"), as: "a\u{202E}txt.exe", index: 0, into: folder0, before: 0).name == "atxt.exe", "as the sheet shows it")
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

    /// Sheets add while the app takes items out and old ones go: each is taken once, or its end
    /// is noted.
    @Test func itemsPutWhileOthersAreTakenAndExpireAreNeverLost() async throws {
        let box = box, target = target, now = now, later = now.addingTimeInterval(8 * 86400)
        let old = try (0..<20).map { _ in try put([]).id }, new = (0..<20).map { _ in UUID() }
        let taken = await withTaskGroup(of: [UUID].self) { g in
            for id in new {
                g.addTask {
                    if let folder = try? box.begin(id, now: later) { try? box.commit(SharedItem(id: id, made: later, target: target), in: folder) }
                    return []
                }
            }
            g.addTask {
                var taken: [UUID] = []
                let end = Date(timeIntervalSinceNow: 10)
                while Set(taken).isSuperset(of: new) == false, Date() < end {
                    for item in box.items() where box.remove(item.id) { taken.append(item.id) }
                    await Task.yield()
                }
                return taken
            }
            g.addTask {
                for _ in 0..<50 {
                    box.sweep(now: later)
                    await Task.yield()
                }
                return []
            }
            return await g.reduce(into: [UUID]()) { $0 += $1 }
        }
        box.sweep(now: later)
        #expect(Set(taken).count == taken.count && Set(taken).isSuperset(of: new))
        #expect(box.ids() == [] && left("tmp").isEmpty)
        #expect(Set(taken).isSuperset(of: old) || box.hasExpired)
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
