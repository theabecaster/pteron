import Foundation
import Testing
@testable import Pteron

/// What a killed run left staged goes at launch, off the main thread, and nothing newer with it.
struct FileStagingTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("zz-staging-\(UUID().uuidString)", isDirectory: true)

    private func write(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        return url
    }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test func leftoversGoAndWhatIsStagedNextStays() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try ["Outgoing", "Incoming", "Shared"].map { try write("\($0)/a/old.txt") }
        let killed = try write("Leftover/b/Outgoing/a/older.txt")
        let other = try write("other.txt")

        let deleting = try #require(FileStaging.clearAll(in: root))
        for url in old { #expect(!exists(url), "out of the way at once") }
        let new = try write("Outgoing/c/new.txt")
        await deleting.value

        #expect(exists(new))
        #expect(exists(other))
        #expect(!exists(killed))
        #expect(!exists(root.appendingPathComponent("Leftover")))
    }

    @Test func nothingLeftMeansNothingToDo() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(FileStaging.clearAll(in: root) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
