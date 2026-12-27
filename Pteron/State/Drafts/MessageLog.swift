import Foundation
import RexKit

/// A message the person sent to an agent from Compose.
struct SentMessage: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var text: String
    var sent: Date
    /// The computer it went to last.
    var server: UUID
}

/// Recent Messages (docs/terminal.md, Recent Messages): what was sent, newest first, and the ones
/// the person kept.
struct MessageLog: Codable, Equatable, Sendable {
    static let current = 1
    static let recentLimit = 20, keptLimit = 30
    /// A recent message goes this long after it was last sent. A kept one stays.
    static let life: TimeInterval = 7 * 24 * 3600
    /// A longer text isn't listed, in bytes.
    static let sizeLimit = 16 * 1024
    /// More than the largest list takes on disk, in bytes: JSON writes a byte of text as six at most.
    static let fileLimit = (recentLimit + keptLimit) * (6 * sizeLimit + 1024)

    var version = Self.current
    private(set) var kept: [SentMessage] = []
    private(set) var recent: [SentMessage] = []

    var isEmpty: Bool { kept.isEmpty && recent.isEmpty }

    /// Neither empty nor too long. The size first: a long text is not looked through.
    private static func fits(_ text: String) -> Bool {
        text.utf8.count <= sizeLimit && !text.allSatisfy(\.isWhitespace)
    }

    /// Whether a list that was read is one this app could have written.
    var isSound: Bool {
        let all = kept + recent
        return kept.count <= Self.keptLimit && recent.count <= Self.recentLimit
            && Set(all.map(\.id)).count == all.count && all.allSatisfy { Self.fits($0.text) }
    }

    /// The text is kept exactly as sent. The same text again moves its row up and makes no second one.
    mutating func add(_ text: String, server: UUID, now: Date) {
        guard Self.fits(text) else { return }
        if let i = kept.firstIndex(where: { $0.text == text }) {
            var message = kept.remove(at: i)
            message.text = text
            message.sent = now
            message.server = server
            return kept.insert(message, at: 0)
        }
        let id = recent.first { $0.text == text }?.id ?? UUID()
        recent.removeAll { $0.id == id }
        recent = Array(([SentMessage(id: id, text: text, sent: now, server: server)] + recent).prefix(Self.recentLimit))
    }

    /// False when no more fit: none that was kept makes room by itself.
    mutating func keep(_ id: UUID) -> Bool {
        guard let i = recent.firstIndex(where: { $0.id == id }) else { return true }
        guard kept.count < Self.keptLimit else { return false }
        kept.insert(recent.remove(at: i), at: 0)
        return true
    }

    /// A recent one again, with its days from now: it may have been sent long ago.
    mutating func dontKeep(_ id: UUID, now: Date) {
        guard let i = kept.firstIndex(where: { $0.id == id }) else { return }
        var message = kept.remove(at: i)
        message.sent = now
        recent = Array(([message] + recent).prefix(Self.recentLimit))
    }

    mutating func delete(_ id: UUID) {
        kept.removeAll { $0.id == id }
        recent.removeAll { $0.id == id }
    }

    mutating func clearRecent() { recent = [] }

    /// Lets the recent ones go that are too old, or whose computer was removed (`servers` nil:
    /// not known).
    mutating func expire(now: Date, servers: Set<UUID>?) {
        // The clock was set back: the days count from now.
        for i in recent.indices where recent[i].sent > now { recent[i].sent = now }
        recent.removeAll { now.timeIntervalSince($0.sent) > Self.life || servers?.contains($0.server) == false }
    }
}

/// Whether what is sent to a pane may be listed: only what an agent takes, never what a shell or
/// a password prompt might. In doubt it isn't.
enum MessageRule {
    /// The program in front is an agent by its own name: a title or a status may be left over from
    /// one that ended. One that waits must say for what, and not for a sign-in.
    static func lists(_ meta: BlockMeta) -> Bool {
        guard meta.isShell, !meta.exited, let program = meta.foreground, AgentKind.fromProgram(program) != nil else { return false }
        return !mayAskForSecret(meta)
    }

    static func mayAskForSecret(_ meta: BlockMeta) -> Bool {
        meta.statuses.values.contains { $0.state == "blocked" && !["question", "permission"].contains($0.waitingFor) }
    }
}
