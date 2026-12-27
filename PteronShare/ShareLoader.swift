import GlanceModel
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Reads what an app shares into an item's folder, one thing at a time. A file goes from disk to
/// disk (`ShareBox.copy`): the system ends an extension that uses much memory.
@MainActor
struct ShareLoader {
    struct Content: Sendable {
        var text: String?
        /// The one link. Several are in the text, in their order.
        var link: String?
        var files: [SharedItem.File] = []
        var bytes: Int64 { files.map(\.size).reduce(0, +) }
    }

    /// One thing the other app hands over: its attachments, and the text beside them.
    struct Part {
        var providers: [NSItemProvider]
        var note: String?
    }

    /// The most a picture that came without a file takes in memory: a screenshot of the largest iPad fits.
    nonisolated static let pictureBytes = 32_000_000

    let box: ShareBox
    let folder: URL

    /// All of it, or an error: nothing is left out without a word.
    func load(_ parts: [Part]) async throws -> Content {
        var content = Content(), words: [(text: String, isLink: Bool)] = [], notes: [String] = []
        func add(_ text: String, isLink: Bool) throws {
            guard !text.allSatisfy(\.isWhitespace) else { return }
            words.append((text, isLink))
            guard words.map(\.text.utf8.count).reduce(0, +) <= ShareBox.textBytes else { throw ShareProblem.tooLong }
        }
        for part in parts {
            for provider in part.providers {
                try Task.checkCancellation()
                switch ShareKind(types: provider.registeredTypeIdentifiers) {
                case .file(let type): content.files.append(try await file(provider, type, content))
                case .fileAddress: content.files.append(try await fileAtAddress(provider, content))
                case .link: try add(try await link(provider), isLink: true)
                case .text(let type): try add(try await text(provider, type), isLink: false)
                case nil: throw ShareProblem.unreadable
                }
            }
            // Some apps give a text alone this way. Beside an attachment it is a caption or a page's title.
            if let note = part.note {
                if part.providers.isEmpty { try add(note, isLink: false) } else { notes.append(note) }
            }
        }
        // Many apps say the same in both places.
        for note in notes where !words.contains(where: { $0.text.contains(note.trimmingCharacters(in: .whitespacesAndNewlines)) }) {
            try add(note, isLink: false)
        }
        let links = words.filter(\.isLink)
        if links.count == 1 { content.link = links[0].text }
        let text = (links.count == 1 ? words.filter { !$0.isLink } : words).map(\.text).joined(separator: "\n\n")
        if !text.isEmpty { content.text = text }
        guard (content.text?.utf8.count ?? 0) + (content.link?.utf8.count ?? 0) <= ShareBox.textBytes else { throw ShareProblem.tooLong }
        guard !content.files.isEmpty || !words.isEmpty else { throw ShareProblem.unreadable }
        return content
    }

    private func file(_ provider: NSItemProvider, _ type: String, _ content: Content) async throws -> SharedItem.File {
        let box = box, folder = folder, index = content.files.count, before = content.bytes, name = provider.suggestedName
        let copied = try await fileCopy(provider, type) { url in
            try box.copy(url, as: Self.name(name, url.pathExtension) ?? url.lastPathComponent, index: index, into: folder, before: before)
        }
        if let copied { return copied }
        // Some apps give the file by its address alone, whatever types they name beside it.
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) { return try await fileAtAddress(provider, content) }
        // A screenshot's preview hands over the picture itself. Nothing else is taken without a file
        // behind it: a film or a document would be in memory as a whole.
        guard UTType(type)?.conforms(to: .image) == true else { throw ShareProblem.unreadable }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<SharedItem.File, any Error>) in
            let done: @Sendable ((any NSSecureCoding)?, (any Error)?) -> Void = { item, _ in
                c.resume(with: Result { try Self.picture(item, name, index: index, before: before, box: box, into: folder) })
            }
            provider.loadItem(forTypeIdentifier: type, options: nil, completionHandler: done)
        }
    }

    /// A picture that came with no file of the system's behind it: a small one at most.
    nonisolated static func picture(_ item: (any NSSecureCoding)?, _ name: String?, index: Int, before: Int64,
                                    box: ShareBox, into folder: URL) throws -> SharedItem.File {
        if let url = item as? URL, url.isFileURL {
            return try scoped(url) { try box.copy($0, as: $0.lastPathComponent, index: index, into: folder, before: before) }
        }
        guard let image = item as? UIImage, image.images == nil, let bitmap = image.cgImage else { throw ShareProblem.unreadable }
        guard bitmap.bytesPerRow * bitmap.height <= pictureBytes else { throw ShareProblem.tooBig }
        // Straight to disk: a second copy of it in memory may be one too many.
        let file = folder.appendingPathComponent("picture.png")
        defer { try? FileManager.default.removeItem(at: file) }
        try autoreleasepool {
            guard let png = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw ShareProblem.noRoom }
            CGImageDestinationAddImage(png, bitmap, nil)
            guard CGImageDestinationFinalize(png) else { throw ShareProblem.noRoom }
        }
        return try box.copy(file, as: Self.name(name, "png") ?? "Image.png", index: index, into: folder, before: before)
    }

    /// What `body` makes of the file the system gives for `type`; nil when it gives none.
    private func fileCopy<T: Sendable>(_ provider: NSItemProvider, _ type: String, _ body: @escaping @Sendable (URL) throws -> T) async throws -> T? {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<T?, any Error>) in
            // The file is there only while this runs.
            let done: @Sendable (URL?, (any Error)?) -> Void = { url, _ in c.resume(with: Result { try url.map(body) }) }
            _ = provider.loadFileRepresentation(forTypeIdentifier: type, completionHandler: done)
        }
    }

    private func fileAtAddress(_ provider: NSItemProvider, _ content: Content) async throws -> SharedItem.File {
        let box = box, folder = folder, index = content.files.count, before = content.bytes
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<SharedItem.File, any Error>) in
            let done: @Sendable (URL?, (any Error)?) -> Void = { url, _ in
                let result = Result<SharedItem.File, any Error> {
                    guard let url, url.isFileURL else { throw ShareProblem.unreadable }
                    return try Self.scoped(url) { try box.copy($0, as: $0.lastPathComponent, index: index, into: folder, before: before) }
                }
                c.resume(with: result)
            }
            _ = provider.loadObject(ofClass: URL.self, completionHandler: done)
        }
    }

    private func link(_ provider: NSItemProvider) async throws -> String {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, any Error>) in
            let done: @Sendable (URL?, (any Error)?) -> Void = { url, _ in
                let result = Result<String, any Error> {
                    guard let url, !url.isFileURL else { throw ShareProblem.unreadable }
                    guard url.absoluteString.utf8.count <= ShareBox.textBytes else { throw ShareProblem.tooLong }
                    return url.absoluteString
                }
                c.resume(with: result)
            }
            _ = provider.loadObject(ofClass: URL.self, completionHandler: done)
        }
    }

    /// From a file where the system gives one, so a text that is too long is never read.
    private func text(_ provider: NSItemProvider, _ type: String) async throws -> String {
        if let text = try await fileCopy(provider, type, Self.read) { return text }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, any Error>) in
            let done: @Sendable ((any NSSecureCoding)?, (any Error)?) -> Void = { item, _ in
                let result = Result<String, any Error> {
                    if let url = item as? URL, url.isFileURL { return try Self.scoped(url, Self.read) }
                    if let data = item as? Data { return try Self.decode(data) }
                    let rich = item as? NSAttributedString
                    // A picture in it would be left out without a word.
                    guard let text = item as? String ?? rich?.string, rich?.containsAttachments(in: NSRange(location: 0, length: rich?.length ?? 0)) != true else {
                        throw ShareProblem.unreadable
                    }
                    guard text.utf8.count <= ShareBox.textBytes else { throw ShareProblem.tooLong }
                    return text
                }
                c.resume(with: result)
            }
            provider.loadItem(forTypeIdentifier: type, options: nil, completionHandler: done)
        }
    }

    /// Reads no more than a text may have, whatever the file says of its size.
    private nonisolated static func read(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try decode(try file.read(upToCount: ShareBox.textBytes + 1) ?? Data())
    }

    /// UTF-8, or UTF-16 that says so at its start.
    nonisolated static func decode(_ data: Data) throws -> String {
        guard data.count <= ShareBox.textBytes else { throw ShareProblem.tooLong }
        let wide = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        guard let text = String(data: data, encoding: wide ? .utf16 : .utf8) else { throw ShareProblem.unreadable }
        return text
    }

    /// The name the app suggests, which has no extension, with the file's.
    private nonisolated static func name(_ suggested: String?, _ ext: String) -> String? {
        guard let suggested, !suggested.isEmpty else { return nil }
        return ext.isEmpty || suggested.lowercased().hasSuffix("." + ext.lowercased()) ? suggested : suggested + "." + ext
    }

    private nonisolated static func scoped<T>(_ url: URL, _ body: (URL) throws -> T) rethrows -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try body(url)
    }
}
