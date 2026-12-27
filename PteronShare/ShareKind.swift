import Foundation
import UniformTypeIdentifiers

/// How one thing an app shares is read, by the types it offers (`NSItemProvider`).
enum ShareKind: Equatable {
    /// A file, read as this type.
    case file(String)
    /// A file that is offered by its address alone.
    case fileAddress
    case link
    case text(String)

    /// Nil for something no draft can hold. A picture or a film is one whatever else comes with
    /// it, a text file is a file, and rich text is taken as its plain text where that is offered.
    init?(types: [String]) {
        let known = types.compactMap { id in UTType(id).map { (id: id, type: $0) } }
        func first(_ wanted: UTType) -> String? {
            // An address is data to the system as well.
            known.first { $0.type.conforms(to: wanted) && !$0.type.conforms(to: .url) }?.id
        }
        if let id = first(.image) ?? first(.movie) {
            self = .file(id)
        } else if known.contains(where: { $0.type.conforms(to: .fileURL) }) {
            self = first(.data).map(Self.file) ?? .fileAddress
        } else if known.contains(where: { $0.type.conforms(to: .url) }) {
            self = .link
        } else if let id = first(.plainText) {
            self = .text(id)
        } else if let id = first(.data) {
            self = .file(id)
        } else {
            return nil
        }
    }
}
