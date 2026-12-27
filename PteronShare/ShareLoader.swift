import GlanceModel
import UIKit
import UniformTypeIdentifiers

/// Reads what an app shares into an item's folder, one thing at a time. A file goes from disk to
/// disk (`ShareBox.copy`): the system ends an extension that uses much memory.
@MainActor
struct ShareLoader {
    struct Content: Sendable {
        var text: String?
        var link: String?
        var files: [SharedItem.File] = []
        var bytes: Int64 { files.map(\.size).reduce(0, +) }
    }

    let box: ShareBox
    let folder: URL

    /// `note`: the text beside the attachments, which some apps give alone. With an attachment it
    /// is a page's title or a caption nobody asked to send.
    func load(_ providers: [NSItemProvider], note: String?) async throws -> Content {
        var content = Content()
        for provider in providers {
            try Task.checkCancellation()
            switch ShareKind(types: provider.registeredTypeIdentifiers) {
            case .file(let type): content.files.append(try await file(provider, type, content))
            case .fileAddress: content.files.append(try await fileAtAddress(provider, content))
            case .link: content.link = try await link(provider)
            case .text(let type): content.text = [content.text, try await text(provider, type)].compactMap(\.self).joined(separator: "\n\n")
            case nil: throw ShareProblem.unreadable
            }
        }
        if providers.isEmpty { content.text = note }
        guard (content.text?.utf8.count ?? 0) <= ShareBox.textBytes else { throw ShareProblem.tooLong }
        let blank = (content.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !content.files.isEmpty || content.link != nil || !blank else { throw ShareProblem.unreadable }
        return content
    }

    private func file(_ provider: NSItemProvider, _ type: String, _ content: Content) async throws -> SharedItem.File {
        let box = box, folder = folder, index = content.files.count, before = content.bytes, name = provider.suggestedName
        do {
            return try await withCheckedThrowingContinuation { (c: CheckedContinuation<SharedItem.File, any Error>) in
                // The file is there only while this runs.
                let done: @Sendable (URL?, (any Error)?) -> Void = { url, _ in
                    let result = Result<SharedItem.File, any Error> {
                        guard let url else { throw ShareProblem.unreadable }
                        return try box.copy(url, as: Self.name(name, url.pathExtension) ?? url.lastPathComponent, index: index, into: folder,
                                            before: before)
                    }
                    c.resume(with: result)
                }
                _ = provider.loadFileRepresentation(forTypeIdentifier: type, completionHandler: done)
            }
        } catch ShareProblem.unreadable {
            // The screenshot editor and some older apps hand over the picture itself.
            return try await withCheckedThrowingContinuation { (c: CheckedContinuation<SharedItem.File, any Error>) in
                let done: @Sendable ((any NSSecureCoding)?, (any Error)?) -> Void = { item, _ in
                    let result = Result<SharedItem.File, any Error> {
                        let ext = UTType(type)?.preferredFilenameExtension ?? ""
                        if let url = item as? URL, url.isFileURL {
                            return try Self.scoped(url) { try box.copy($0, as: $0.lastPathComponent, index: index, into: folder, before: before) }
                        }
                        if let image = item as? UIImage, let png = image.pngData() {
                            return try box.write(png, as: Self.name(name, "png") ?? "Image.png", index: index, into: folder, before: before)
                        }
                        if let data = item as? Data {
                            let fallback = ext.isEmpty ? "File" : "File." + ext
                            return try box.write(data, as: Self.name(name, ext) ?? fallback, index: index, into: folder, before: before)
                        }
                        throw ShareProblem.unreadable
                    }
                    c.resume(with: result)
                }
                provider.loadItem(forTypeIdentifier: type, options: nil, completionHandler: done)
            }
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

    private func text(_ provider: NSItemProvider, _ type: String) async throws -> String {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, any Error>) in
            let done: @Sendable ((any NSSecureCoding)?, (any Error)?) -> Void = { item, _ in
                let result = Result<String, any Error> {
                    if let text = item as? String { return text }
                    if let rich = item as? NSAttributedString { return rich.string }
                    if let data = item as? Data, let text = String(data: data, encoding: .utf8) { return text }
                    if let url = item as? URL, url.isFileURL {
                        return try Self.scoped(url) {
                            let size = try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                            guard size <= ShareBox.textBytes else { throw ShareProblem.tooLong }
                            return try String(contentsOf: $0, encoding: .utf8)
                        }
                    }
                    throw ShareProblem.unreadable
                }
                c.resume(with: result)
            }
            provider.loadItem(forTypeIdentifier: type, options: nil, completionHandler: done)
        }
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
