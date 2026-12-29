import Foundation

/// What waits in a pane's Compose until the person sends it.
struct ComposeDraft: Codable, Equatable, Sendable {
    /// The most files one draft holds, and the most all drafts' files weigh (`Prefs`, Fixed choices).
    static let fileLimit = 10
    static let bytesLimit: Int64 = 200_000_000

    /// Which one it is, from its first character until it is sent, however often it changes.
    var id = UUID()
    var text = ""
    var files: [DraftFile] = []
    /// When the person or something they asked for last changed it.
    var edited = Date.distantPast
    /// The agent it is for, when it holds something meant for one: it is sent to no other program.
    var recipient: FrontProgram?
    /// What was shared from other apps and is part of it now, by the ids it was on disk under
    /// before (`ComposeSlot.arrive`): the drafts on disk may still name those. Nil for none.
    var joined: [UUID]?
    /// A message, or a reply from a notification (`ReplySender`), that may stand in the pane already,
    /// whole or in part, or was sent there. Compose says so. Nil for any other.
    var maybeTyped: Bool?

    var isEmpty: Bool { text.isEmpty && files.isEmpty }

    /// The draft that takes this one's place once it was emptied by hand: another one, for nobody yet.
    /// What was shared into this one may still be on disk, and goes with the next that is sent.
    var next: ComposeDraft { ComposeDraft(joined: joined) }
}

/// A file in a draft: a copy in the drafts' folder, kept until the message has left.
struct DraftFile: Codable, Equatable, Identifiable, Sendable {
    /// Names the folder of its own that the copy is in. Another copy (`ImagePrep`) is another id.
    var id: UUID
    var name: String
    var size: Int64
    /// The copy it was made from (`ImagePrep`): the drafts on disk may still name that one.
    var original: UUID?
    /// It is what goes: an image without its location, in a form agents read.
    var prepared = false
    /// Its location couldn't be removed, and the person hasn't said that it may go anyway.
    var locationKept = false
    /// Where it is on the pane's computer, and since when.
    var remotePath: String?
    var uploadedAt: Date?

    /// The computer cleans the folder uploads go into, so an old one is uploaded again.
    static let uploadLife: TimeInterval = 12 * 3600

    func isUploaded(at now: Date) -> Bool {
        guard remotePath != nil, let uploadedAt else { return false }
        return now.timeIntervalSince(uploadedAt) < Self.uploadLife
    }
}

extension DraftFile {
    init?(_ copy: StagedFile) {
        guard let id = UUID(uuidString: copy.url.deletingLastPathComponent().lastPathComponent) else { return nil }
        self.init(id: id, name: copy.name, size: copy.size)
    }
}

/// What a source adds to a draft (`ComposeIntake`).
enum DraftPiece: Equatable, Sendable {
    /// As it is.
    case text(String)
    /// Text to answer, cleaned already: each line gets "> ".
    case quote(String)
    /// A copy the app owns; the draft takes it over.
    case file(StagedFile)
}

/// One thing to add. The same item is added once, however often it is handed over.
struct DraftItem: Equatable, Sendable {
    var id = UUID()
    var pieces: [DraftPiece]
    var files: [StagedFile] { pieces.compactMap { if case .file(let f) = $0 { f } else { nil } } }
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
            case .file:
                // Files are never part of the text: their paths join it as it is sent.
                continue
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
