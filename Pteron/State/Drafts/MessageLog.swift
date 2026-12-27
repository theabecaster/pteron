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

    var version = Self.current
    private(set) var kept: [SentMessage] = []
    private(set) var recent: [SentMessage] = []

    var isEmpty: Bool { kept.isEmpty && recent.isEmpty }

    /// The same text again moves its row up and makes no second one.
    mutating func add(_ text: String, server: UUID, now: Date) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= Self.sizeLimit else { return }
        if let i = kept.firstIndex(where: { $0.text == text }) {
            var message = kept.remove(at: i)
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
    /// Shells `ProcessNames.shells` doesn't have, and programs that ask for a password.
    private static let others: Set<String> = ["csh", "tcsh", "nu", "elvish", "xonsh", "pwsh", "powershell", "cmd",
                                              "sudo", "su", "doas", "passwd", "login"]

    static func lists(_ meta: BlockMeta?) -> Bool {
        guard let meta, !meta.exited, meta.hasAgent,
              !meta.statuses.values.contains(where: { $0.state == "blocked" && $0.waitingFor == "auth" }) else { return false }
        guard var program = meta.foreground?.lowercased(), !program.isEmpty else { return meta.topStatus != nil }
        if AgentKind.fromProgram(program) != nil { return true }
        if program.hasSuffix(".exe") { program.removeLast(4) }
        // A title or a status may be left over from an agent that ended.
        if ProcessNames.isShell(program) || ProcessNames.isRemoteWrapper(program) || others.contains(program) { return false }
        return meta.topStatus != nil
    }
}
