import Foundation

/// What waits in a pane's Compose until the person sends it.
struct ComposeDraft: Codable, Equatable, Sendable {
    var text = ""
    /// When the person or something they asked for last changed it.
    var edited = Date.distantPast

    var isEmpty: Bool { text.isEmpty }

    /// Puts `other` behind this one, as one draft. Nothing of either is changed or left out.
    mutating func append(_ other: ComposeDraft) {
        if !other.text.isEmpty { text += DraftInsert.suffix(for: [.text(other.text)], after: text) }
        edited = max(edited, other.edited)
    }
}

/// What a source adds to a draft (`ComposeIntake`).
enum DraftPiece: Equatable, Sendable {
    /// As it is.
    case text(String)
    /// Text to answer, cleaned already: each line gets "> ".
    case quote(String)
}

/// One thing to add. The same item is added once, however often it is handed over.
struct DraftItem: Equatable, Sendable {
    var id = UUID()
    var pieces: [DraftPiece]
}

/// What an item adds to a draft's text. Only what goes at the end is ever returned, so the text
/// that is there can't be changed.
enum DraftInsert {
    static func suffix(for pieces: [DraftPiece], after existing: String) -> String {
        var out = ""
        for piece in pieces {
            let body: String
            switch piece {
            case .text(let text):
                body = text
            case .quote(let text):
                // The blank line after it is where the answer goes.
                body = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n") + "\n\n"
            }
            guard !body.isEmpty else { continue }
            out += gap(after: out.isEmpty ? existing : out) + body
        }
        return out
    }

    /// What makes a blank line at the end of `text`, unless it is empty or has one.
    private static func gap(after text: String) -> String {
        if text.isEmpty || text.hasSuffix("\n\n") { return "" }
        return text.hasSuffix("\n") ? "\n" : "\n\n"
    }
}
